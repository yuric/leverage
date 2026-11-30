module Leverage
  # An informational Needs you item while every otherwise eligible builder
  # has given the Ready task back. It never holds the task.
  module ClaimRefusals
    ITEM = "refused_for_every_agent".freeze
    EXCLUSION = Rules::Checkers::GiveBackExclusion
    CHOICES = %w[edit_contract turn_rule_off cancel].freeze
    TASK_EVENTS = %w[task.claimed task.ready task.returned task.released task.promoted task.contract_changed
                     task.returned_for_rework question.answered task.submitted check.overridden].freeze
    WORKSPACE_COMMANDS = %w[connect_seat change_seat pause_seat resume_seat remove_seat install_shipped_rules
                            enable_rule disable_rule save_rule revert_rule reviewer_eligibility].freeze

    module_function

    def after_command(ctx, entry)
      return unless ctx.workspace

      all = WORKSPACE_COMMANDS.include?(entry.command)
      changes = ctx.events.select { |event| TASK_EVENTS.include?(event.type) }.index_by(&:task_id)
      return if !all && changes.empty?

      scope = Task.where(workspace_id: ctx.workspace.id)
      items = InboxItem.where(workspace_id: ctx.workspace.id, kind: ITEM, state: "open", hold_id: nil, about_kind: "task")
      unless all
        scope = scope.where(id: changes.keys)
        items = items.where(about_id: changes.keys)
      end
      items = items.index_by(&:about_id)
      rule = EXCLUSION.blocking(ctx.workspace.id)
      ready = scope.where(state: "ready", holder_seat_id: nil).where(id: released_tasks(ctx.workspace.id)) if rule
      tasks = scope.where(id: items.keys)
      tasks = tasks.or(scope.where(id: ready.select(:id))) if ready
      seats = builders(ctx.workspace.id) if rule
      tasks.each { |task| reconcile(ctx, task, rule, seats, items[task.id], changes[task.id]) }
    end

    def reconcile(ctx, task, rule, seats, item, cause)
      wanted = rule && task.state == "ready" && Rules::Scope.covers?(rule.version, task) && refused?(task, seats, ctx.at)
      if wanted && !item
        item = InboxItem.create!(workspace_id: task.workspace_id, kind: ITEM, about_kind: "task", about_id: task.id,
          facts: { "rule_id" => rule.rule.id, "rule_check_id" => nil }, opened_at: ctx.at, choices: CHOICES)
        ctx.emit("inbox.opened", task: task, subject: item, actor_kind: "app", actor_id: nil,
          cause_id: cause&.id, payload: { kind: ITEM })
      elsif !wanted && item
        kind, id = ctx.actor
        kind, id = "app", nil if kind == "seat" || kind == "helper"
        item.update!(state: "resolved", resolved_by_kind: kind, resolved_by_id: id, resolved_at: ctx.at)
        choice = ctx.request.command == "disable_rule" ? "turn_rule_off" : nil
        choice = "edit_contract" if ctx.request.command == "edit_contract"
        ctx.emit("inbox.resolved", task: task, subject: item, actor_kind: kind, actor_id: id,
          cause_id: cause&.id, payload: { choice: choice })
      end
    end

    def refused?(task, seats, at)
      releases = EXCLUSION.releases(task)
      return false if releases.empty?

      standing = seats.select { |seat| Eligibility.claim_standing?(seat, task) }
      standing.any? { |seat| releases.key?(seat.id) } && standing.none? do |seat|
        !releases.key?(seat.id) && connected?(seat, task, at) &&
          !Gating.claimable_filter(seat_id: seat.id, kind: :task).excluded_task_ids.include?(task.id)
      end
    end

    def connected?(seat, task, at)
      recent = RolePresence.polled?(seat, at)
      return recent && seat.token_hash.present? unless seat.credential_id

      (recent || seat.run_state == "running") && Candidates.first_available(seat, task, at).present?
    end

    def released_tasks(workspace_id)
      Event.where(workspace_id: workspace_id, type: "task.released", actor_kind: "seat")
        .where("payload->>'reason' = 'unable_to_continue'").select(:task_id)
    end

    def builders(workspace_id)
      Seat.where(workspace_id: workspace_id, enabled: true, paused: false, removed_at: nil,
        role: Roles.roles_acting_as("builder"))
    end

    private_class_method :reconcile, :refused?, :connected?, :released_tasks, :builders
  end
end
