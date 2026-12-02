module Leverage
  module Transitions
    module Entries
      class SaveView < Entry
        def load(ctx)
          params = ctx.request.params
          @view = if params["id"]
            SavedView.find_by(workspace_id: ctx.workspace.id, id: params["id"]) || raise(NotFound, "No such view")
          else
            SavedView.new(workspace_id: ctx.workspace.id)
          end
          @attributes = params.slice("name", "position", "filters", "layout", "grouping", "sorting").symbolize_keys
          name = @attributes.fetch(:name)
          raise Invalid, "A view needs a name." if name.include?("\u0000") || name.strip.empty?

          @attributes[:name] = name.strip
          # PostgreSQL stores positions as a signed 32-bit integer.
          raise Invalid, "View position is out of range." if @attributes.fetch(:position) > 2_147_483_647
        end

        def refusals(_ctx)
          [ state_refusal(nil) ].compact
        end

        def perform(ctx)
          SavedViews.save(ctx, @view, **@attributes)
          @result = { "view_id" => @view.id }
        end
      end
    end
  end
end
