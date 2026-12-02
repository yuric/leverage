module Leverage
  module Transitions
    module Entries
      class ChangeLabel < Entry
        def load(ctx)
          @label = Labels.active(ctx.workspace.id).find_by(id: ctx.request.params["id"]) ||
            raise(NotFound, "No such label")
          @attributes = Labels.attributes(ctx.request.params)
        end

        def refusals(ctx)
          duplicate = Labels.duplicate?(ctx.workspace.id, @attributes.fetch(:name), except: @label.id)
          [ state_refusal(nil), ("duplicate_name" if duplicate) ].compact
        end

        def perform(ctx)
          @label.update!(@attributes)
          ctx.emit("label.changed", subject: @label)
          @result = nil
        end
      end
    end
  end
end
