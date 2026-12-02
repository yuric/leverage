module Leverage
  module Transitions
    module Entries
      class ClearDelegate < Entry
        def load(ctx)
          @task = Task.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
        end

        def refusals(_ctx) = [ Delegations.owner_change_refusal(@task, command) ].compact

        def perform(ctx)
          Delegations.clear(ctx, @task, reason: "owner_cleared")
          @result = nil
        end
      end
    end
  end
end
