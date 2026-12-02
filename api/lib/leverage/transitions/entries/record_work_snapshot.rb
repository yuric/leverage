module Leverage
  module Transitions
    module Entries
      # Record work snapshot (PRD FR-173): the helper, acting as the app,
      # answers the round's snapshot_work request with the snapshot's hash
      # and path. The hash and the path go on the round's review; the hash
      # alone goes in task.snapshot_recorded. The review is offered from now
      # on, with the path as its work reference. A snapshot_failed hold a
      # timed-out request opened closes. Refused invalid_state unless the
      # call names the round's unfinished request and the round has no
      # snapshot yet (decisions.md, the re-review, N5).
      #
      # Params: id (the task), helper_request_id, snapshot_hash, snapshot_path.
      class RecordWorkSnapshot < Entry
        def load(ctx)
          @params = ctx.request.params
          @task = Task.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
          @action = HostedApps.open_deploy(@task)
          @request = @action && HostedApps.named(@task, HostedApps::SNAPSHOT, @params["helper_request_id"], action: @action)
        end

        def refusals(ctx)
          requested = @request && @action.state == "contracted" && HostedApps.snapshot_hash(@task).nil? &&
            HostedApps.round_review(@task)
          [ HostedApps.helper_refusal(ctx), state_refusal(@task.state, [ requested ? "snapshot_requested" : "no_snapshot_requested" ]) ].compact
        end

        def perform(ctx)
          HostedApps.round_review(@task).update!(snapshot_hash: @params["snapshot_hash"], snapshot_path: @params["snapshot_path"])
          HostedApps.finish(ctx, @request)
          ctx.emit("task.snapshot_recorded", task: @task,
            payload: { action_id: @action.id, snapshot_hash: @params["snapshot_hash"] })
          held = HostedApps.open_hold(@task, "snapshot_failed")
          Holds.close(ctx, hold: held, task: @task) if held
          @result = nil
        end
      end
    end
  end
end
