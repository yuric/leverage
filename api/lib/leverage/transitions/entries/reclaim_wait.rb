module Leverage
  module Transitions
    module Entries
      # The sweep's timer for Ready waits after expiry. Each due task has
      # its own policy evaluation and effective time within this batch.
      class ReclaimWait < Entry
        BATCH = 100

        def perform(ctx)
          limit = Integer(ctx.request.params.fetch("limit", BATCH))
          due = Leverage::ReclaimWait.due(ctx.workspace.id, ctx.at, limit: limit)
          opened = due.filter_map do |task, expiry_id, due_at|
            task.id if Leverage::ReclaimWait.notify(ctx, task, expiry_id, due_at)
          end
          @result = { "notified_task_ids" => opened }
        end
      end
    end
  end
end
