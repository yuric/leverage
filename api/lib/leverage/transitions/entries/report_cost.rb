module Leverage
  module Transitions
    module Entries
      # report_cost: a seat reports tokens and spend since its last report
      # on a task (Costs.report). It may be the seat that holds the task,
      # one that holds a claimed job on it (Jobs.held: a check, a draft,
      # a question or an approval; the event's subject is the job, so its
      # spend counts against the project only, AP-10), or the reviewer of
      # its open review (the subject is the review). Anyone else is
      # refused as before: lease_expired, task_cancelled or not_holder,
      # and forbidden for a seat that cannot build. The state table gives
      # each task state its row.
      #
      # A report with run_ceiling_reached true, sent when the runner
      # stopped a token's run at its per-run spend ceiling, then holds the
      # task with budget, whichever of the three sent it (FR-077, ADR 0024
      # item 16).
      class ReportCost < Entry
        def load(ctx)
          @params = ctx.request.params
          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) || raise(NotFound, "No such seat")
          @task = Task.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
          if @params["job_id"]
            @job = Job.find_by(workspace_id: ctx.workspace.id, task_id: @task.id, id: @params["job_id"]) || raise(NotFound, "No such job")
            @live_job = Jobs.live_held_by(ctx.workspace.id, [ @seat.id ], ctx.at).exists?(id: @job.id)
            return
          end
          return if @task.holder_seat_id == @seat.id

          @job = Jobs.held(@seat, ctx.at)
          @job = nil unless @job&.task_id == @task.id
          @review = Review.find_by(workspace_id: @task.workspace_id, task_id: @task.id, reviewer_seat_id: @seat.id, verdict: nil) unless @job
        end

        def refusals(_ctx)
          return [ "invalid_state" ] if @params["job_id"] && !@live_job

          codes = if @job then []
          elsif @review then Eligibility.review_refusals(@review, @seat)
          else Eligibility.task_refusals(@task, @seat)
          end
          (codes << state_refusal(@task.state)).compact
        end

        # The hook runs from Costs, after the event and the new sums exist.
        def hook = nil

        def perform(ctx)
          ceiling_reached = @params["run_ceiling_reached"] == true
          reported = Costs.report(ctx, task: @task, subject: @job || @review, tokens: @params.fetch("tokens"),
            spend: @params.fetch("spend"), run_ceiling_reached: ceiling_reached)
          Costs.run_ceiling_reached(ctx, @task.reload, cause: reported) if ceiling_reached
        end
      end
    end
  end
end
