module Leverage
  module Transitions
    module Entries
      class CreateLabel < Entry
        def load(ctx)
          @attributes = Labels.attributes(ctx.request.params)
        end

        def refusals(ctx)
          duplicate = Labels.duplicate?(ctx.workspace.id, @attributes.fetch(:name))
          [ state_refusal(nil), ("duplicate_name" if duplicate) ].compact
        end

        def perform(ctx)
          label = Label.create!(workspace_id: ctx.workspace.id, **@attributes)
          ctx.emit("label.created", subject: label)
          @result = { "label_id" => label.id }
        end
      end
    end
  end
end
