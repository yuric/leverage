module Leverage
  module Transitions
    module Entries
      # Record image digest (PRD FR-174, FR-176): the helper answers the
      # action's build_image request with the image's digest and the hash it
      # took of the snapshot just before the build, which must equal the one
      # recorded at Submit. The action records the digest
      # (action.image_recorded) and leaves awaiting_build (action.requested);
      # a build_unavailable hold closes; then the action's gates run at
      # action.requested and the task holds with owner_approval: the
      # approval policy never runs for a deploy (Rules::Scope).
      #
      # Params: id (the action), helper_request_id, image_digest, snapshot_hash.
      class RecordImageDigest < Entry
        def load(ctx)
          @params = ctx.request.params
          @action = Action.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          @request = HostedApps.deploy?(@action) &&
            HostedApps.named(@task, HostedApps::BUILD, @params["helper_request_id"], action: @action)
        end

        def refusals(ctx)
          matches = @request && @action.state == "awaiting_build" && @params["snapshot_hash"] == HostedApps.snapshot_hash(@task)
          [ HostedApps.helper_refusal(ctx), state_refusal(@task.state, [ matches ? "snapshot_hash_matches" : "snapshot_hash_differs" ]) ].compact
        end

        def perform(ctx)
          HostedApps.finish(ctx, @request)
          Actions.record_image(ctx, @action, image_digest: @params["image_digest"], snapshot_hash: @params["snapshot_hash"])
          held = HostedApps.open_hold(@task, "build_unavailable")
          Holds.close(ctx, hold: held, task: @task) if held
          Gate.request_action(ctx, @action.reload)
          @result = nil
        end
      end
    end
  end
end
