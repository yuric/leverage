module Leverage
  module Transitions
    module Entries
      class RemoveView < Entry
        def load(ctx)
          @view = SavedView.find_by(workspace_id: ctx.workspace.id, id: ctx.request.params["id"]) ||
            raise(NotFound, "No such view")
        end

        def refusals(_ctx)
          [ state_refusal(nil) ].compact
        end

        def perform(ctx)
          SavedViews.remove(ctx, @view)
          @result = nil
        end
      end
    end
  end
end
