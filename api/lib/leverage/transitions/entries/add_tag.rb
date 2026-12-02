module Leverage
  module Transitions
    module Entries
      class AddTag < Entry
        def load(ctx)
          params = ctx.request.params
          @task = Task.find_by!(workspace_id: ctx.workspace.id, id: params.fetch("id"))
          @tags = TaskTags::SetChange.new(ctx, @task, [ params.except("id") ], replace: false, project_id: @task.project_id)
        rescue ActiveRecord::RecordNotFound
          raise NotFound, "No such task"
        end

        def refusals(_ctx) = [ state_refusal(@task.state), *@tags.refusals ].compact

        def perform(ctx)
          @result = { "tag_id" => @tags.apply(ctx, @task).sole.id }
        end
      end
    end
  end
end
