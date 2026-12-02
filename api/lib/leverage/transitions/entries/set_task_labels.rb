module Leverage
  module Transitions
    module Entries
      class SetTaskLabels < Entry
        def load(ctx)
          @task = Task.find_by(workspace_id: ctx.workspace.id, id: ctx.request.params["id"]) ||
            raise(NotFound, "No such task")
          @ids = Labels.by_ids(ctx.workspace.id, ctx.request.params.fetch("label_ids"))
        end

        def refusals(_ctx)
          [ state_refusal(@task.state), ("invalid_state" unless @ids) ].compact
        end

        def perform(ctx)
          Labels.replace(ctx, @task, @ids)
          @result = nil
        end
      end
    end
  end
end
