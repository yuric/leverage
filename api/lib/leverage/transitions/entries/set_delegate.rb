module Leverage
  module Transitions
    module Entries
      class SetDelegate < Entry
        def load(ctx)
          params = ctx.request.params
          @task = Task.find_by(id: params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
          @seat = Seat.find_by(id: params["delegate_seat_id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such seat")
        end

        def refusals(_ctx) = Delegations.set_refusals(@task, @seat)

        def perform(ctx)
          Delegations.set(ctx, @task, @seat)
          @result = nil
        end
      end
    end
  end
end
