module Leverage
  module Transitions
    module Entries
      class RequestAccess < Entry
        def load(ctx)
          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) || raise(NotFound, "No such seat")
          @task = Task.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
        end

        def refusals(_ctx)
          (Eligibility.task_refusals(@task, @seat) << state_refusal(@task.state)).compact
        end

        def perform(ctx)
          @task.update!(resume_pending_since: nil) if @task.resume_pending_since
          kind, id = ctx.actor
          Holds.open(ctx, task: @task, reason: "access", actor_kind: kind, actor_id: id) do |hold|
            hold.update!(detail: ctx.request.params.fetch("description"))
            request = AccessRequest.create!(workspace_id: @task.workspace_id, task_id: @task.id, hold_id: hold.id,
              asking_seat_id: @seat.id, opened_at: ctx.at, solutions: ctx.request.params["solutions"])
            facts = { "access_request_id" => request.id, "asking_seat_id" => @seat.id }
            @result = facts.merge("hold_id" => hold.id)
            facts
          end
        end
      end
    end
  end
end
