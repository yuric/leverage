module Leverage
  # Records spend under the workspace lock, then applies the budget policy
  # to the updated amounts. Jobs count against the project only (AP-10).
  module Costs
    HOOK = "cost.reported".freeze
    # The most a task's or a project's total holds (spent is numeric(14,6)).
    MAX_SPEND = BigDecimal("99999999.999999")
    # The most one report may carry: far below the total's ceiling, so that
    # one report, which is self-reported and cannot be taken back, never
    # uses up the room every later verdict and job result of the project
    # needs.
    MAX_REPORT_SPEND = BigDecimal("100000")
    MAX_TOKENS = (1 << 63) - 1

    # Gate uses the recorded event as its subject. The row's pre-transition
    # gate cannot supply it, because the event does not exist yet (DB-27).
    PolicyHook = Data.define(:event) do
      def hook = HOOK

      def gate_request_fields(_ctx)
        inputs = HookInputs.for(hook: HOOK, task: nil, params: { "event_id" => event.id })
        { task_id: event.task_id, project_id: event.project_id, round: event.round, subject_kind: "event",
          subject_id: event.id, inputs: inputs }
      end
    end
    private_constant :PolicyHook

    module_function

    def report(ctx, task:, subject:, tokens:, spend:, project_id: task&.project_id, run_ceiling_reached: false)
      amount = report_amount(tokens, spend)
      task_total = total(task.spent, amount) if task && !subject.is_a?(Job)
      project = Projects.add_spend(ctx, project_id, amount) if project_id
      task.update!(spent: task_total) if task_total
      payload = { tokens: tokens, spend: amount.to_f, run_ceiling_reached: run_ceiling_reached }
      event = ctx.emit("cost.reported", task: task, project_id: project_id, subject: subject, payload: payload)

      result = Transitions::Gate.call(ctx, PolicyHook.new(event))
      result.evaluation.effects.each do |effect|
        check = result.checks.find { |row| row.rule_id == effect.rule_id }
        cause = ctx.events.reverse.find { |written| written.type == "check.finished" && written.subject_id == check&.id }
        case effect.effect
        when "project_paused"
          Projects.pause(ctx, project, by: :budget, cause: cause, rule_id: effect.rule_id) if project && !project.paused?
        when "task_held"
          hold_task(ctx, task, rule_id: effect.rule_id, cause: cause) if task && !subject.is_a?(Job)
        end
      end
      event
    end

    def report_amount(tokens, spend)
      if tokens.is_a?(Integer) && tokens.between?(0, MAX_TOKENS) && spend.is_a?(Numeric) &&
          spend.between?(0, MAX_REPORT_SPEND)
        return BigDecimal(spend.to_s).round(6)
      end

      raise Transitions::Invalid, "Tokens or spend are outside the supported range."
    end

    # A verdict can wait for a gate. Check the totals when it is submitted
    # and when it re-enters so a job can settle even if its own cost uses
    # the capacity the verdict needed.
    def validate_verdict!(task, tokens:, spend:)
      amount = report_amount(tokens, spend)
      return if amount.zero?

      total(task.spent, amount)
      if task.project_id
        project = Project.find_by!(workspace_id: task.workspace_id, id: task.project_id)
        total(project.spent, amount)
      end
    end

    def total(previous, amount)
      sum = previous + amount
      raise Transitions::Invalid, "The reported spend exceeds the supported total." if sum > MAX_SPEND

      sum
    end

    def cap_changed(ctx, task)
      return if task.budget_cap && task.budget_cap <= task.spent

      cause = ctx.events.reverse.find { |event| event.task_id == task.id && %w[task.changed task.contract_changed].include?(event.type) }
      Holds.open_holds(task).select { |hold| hold.reason == "budget" }.each do |hold|
        Holds.close(ctx, task: task, hold: hold, choice: "raise_cap", cause_id: cause&.id)
      end
    end

    # FR-077, ADR 0024 item 16: the runner stopped a token's run at the
    # credential's per-run spend ceiling. The task is held with budget,
    # whatever its own cap, so the owner decides in Task budget reached
    # before more is spent; the hold names no rule. cause is the
    # cost.reported Event of the report that said so.
    def run_ceiling_reached(ctx, task, cause:)
      hold_task(ctx, task, rule_id: nil, cause: cause)
    end

    def hold_task(ctx, task, rule_id:, cause:)
      return if Holds.ended?(ctx, task) || Holds.open_holds(task).any? { |hold| hold.reason == "budget" }

      Holds.open(ctx, task: task, reason: "budget", rule_id: rule_id, cause_id: cause&.id)
    end

    private_class_method :hold_task
  end
end
