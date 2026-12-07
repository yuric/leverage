module Leverage
  module Transitions
    module Entries
      # remove_wait (FR-224): the "Remove the wait" choice of the Needs you
      # item "Waits for a cancelled task". The owner removes every open Wait
      # tag of the task that names a cancelled task; the item closes, and
      # the task is offered once no other open Wait tag remains.
      #
      # Params: id (the waiting task).
      class RemoveWait < Entry
        def load(ctx)
          @task = Task.find_by(workspace_id: ctx.workspace.id, id: ctx.request.params["id"]) || raise(NotFound, "No such task")
        end

        def refusals(_ctx)
          codes = [ state_refusal(@task.state) ]
          codes << "invalid_state" unless WaitCancelled.cancelled_waits(@task).exists?
          codes.compact
        end

        def perform(ctx)
          rows = WaitCancelled.cancelled_waits(@task).to_a
          rows.each { |row| TaskTags.remove(ctx, @task, row, reconcile: false) }
          WaitCancelled.reconcile(ctx, @task, cause: ctx.events.last)
          @result = nil
        end
      end
    end
  end
end
