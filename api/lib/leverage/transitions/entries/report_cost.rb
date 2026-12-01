module Leverage
  module Transitions
    module Entries
      # report_cost: a holder reports tokens and spend since its last
      # report (Costs.report). A report with run_ceiling_reached true, sent
      # when the runner stopped a token's run at its per-run spend ceiling,
      # then holds the task with budget (FR-077, ADR 0024 item 16).
      class ReportCost < Entry
        def load(ctx)
          @params = ctx.request.params
          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) || raise(NotFound, "No such seat")
          @task = Task.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
        end

        def refusals(_ctx)
          (Eligibility.task_refusals(@task, @seat) << state_refusal(@task.state)).compact
        end

        # The hook runs from Costs, after the event and the new sums exist.
        def hook = nil

        def perform(ctx)
          reported = Costs.report(ctx, task: @task, subject: nil, tokens: @params.fetch("tokens"), spend: @params.fetch("spend"))
          Costs.run_ceiling_reached(ctx, @task.reload, cause: reported) if @params["run_ceiling_reached"] == true
        end
      end
    end
  end
end
