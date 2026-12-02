module Leverage
  module Transitions
    module Entries
      # Retry snapshot (PRD FR-173): the owner's Try again on Work snapshot
      # failed. The hold closes, an earlier unfinished snapshot_work request
      # is superseded, and a new one is queued.
      #
      # Params: id (the task).
      class RetrySnapshot < Entry
        def load(ctx)
          @task = Task.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
          @hold = HostedApps.open_hold(@task, "snapshot_failed")
          @action = HostedApps.open_deploy(@task)
        end

        def refusals(_ctx)
          held = @hold && @action
          [ state_refusal(@task.state, [ held ? "held_snapshot_failed" : "not_held_snapshot_failed" ]) ].compact
        end

        def perform(ctx)
          HostedApps.withdraw(ctx, @task, HostedApps::SNAPSHOT)
          Holds.close(ctx, hold: @hold, task: @task, choice: "try_again")
          HostedApps.queue_snapshot(ctx, @task, @action)
          @result = nil
        end
      end
    end
  end
end
