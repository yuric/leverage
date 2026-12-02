module Leverage
  module Transitions
    module Entries
      class RemoveLabel < Entry
        def load(ctx)
          @label = Labels.active(ctx.workspace.id).find_by(id: ctx.request.params["id"]) ||
            raise(NotFound, "No such label")
        end

        def refusals(_ctx)
          [ state_refusal(nil) ].compact
        end

        def perform(ctx)
          Labels.remove(ctx, @label)
          @result = nil
        end
      end
    end
  end
end
