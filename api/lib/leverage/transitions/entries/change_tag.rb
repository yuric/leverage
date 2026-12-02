module Leverage
  module Transitions
    module Entries
      class ChangeTag < TagEntry
        def load(ctx)
          super
          @change = TaskTags::SetChange.new(ctx, @task, [ @params.slice("revision", "kind").merge("id" => @tag.id) ],
            replace: false, project_id: @task.project_id)
        end

        def refusals(ctx) = super + @change.refusals

        def perform(ctx)
          @change.apply(ctx, @task)
        end
      end
    end
  end
end
