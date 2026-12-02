module Leverage
  module Transitions
    module Entries
      class RemoveTag < TagEntry
        def perform(ctx)
          TaskTags.remove(ctx, @task, @tag)
        end
      end
    end
  end
end
