module Leverage
  module Transitions
    module Entries
      # Report snapshot failed (PRD FR-172, FR-173): the helper could not
      # snapshot the work folder. Its request fails, and the task holds with
      # snapshot_failed, whose Work snapshot failed item names the cause.
      # Refused invalid_state unless the call names the round's unfinished
      # snapshot_work request of an open deploy, or while the task is held
      # with snapshot_failed already (the re-review, N6).
      #
      # Params: id (the task), helper_request_id, cause.
      class ReportSnapshotFailed < Entry
        def load(ctx)
          @params = ctx.request.params
          @task = Task.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such task")
          @action = HostedApps.open_deploy(@task)
          @request = @action && HostedApps.named(@task, HostedApps::SNAPSHOT, @params["helper_request_id"], action: @action)
        end

        def refusals(ctx)
          guards = if @request && @action.state == "contracted"
            [ "hosted_request_named", HostedApps.open_hold(@task, "snapshot_failed") ? "held_snapshot_failed" : "not_held_snapshot_failed" ]
          else
            [ "hosted_request_not_named" ]
          end
          [ HostedApps.helper_refusal(ctx), state_refusal(@task.state, guards) ].compact
        end

        def perform(ctx)
          HostedApps.finish(ctx, @request, state: "failed")
          HostedApps.hold(ctx, @task, "snapshot_failed", @action, cause: @params["cause"], **HostedApps.as_caller(ctx))
          @result = nil
        end
      end
    end
  end
end
