module Leverage
  module Transitions
    module Entries
      # Report deploy failed (PRD FR-180): a step after Start action failed
      # (the push, the health check, the hosting service, the receipt). The
      # deploy_app request fails and the task holds with deploy_failed,
      # whose Deploy failed item names the cause. Refused invalid_state
      # unless the call names the action's unfinished deploy_app request
      # while the deploy is approved or started, or while the task is held
      # with deploy_failed already (the re-review, N6).
      #
      # Params: id (the action), helper_request_id, cause.
      class ReportDeployFailed < Entry
        def load(ctx)
          @params = ctx.request.params
          @action = Action.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          @request = HostedApps.deploy?(@action) &&
            HostedApps.named(@task, HostedApps::DEPLOY_APP, @params["helper_request_id"], action: @action)
        end

        def refusals(ctx)
          guards = if @request && %w[approved started].include?(@action.state)
            [ "hosted_request_named", HostedApps.open_hold(@task, "deploy_failed") ? "held_deploy_failed" : "not_held_deploy_failed" ]
          else
            [ "hosted_request_not_named" ]
          end
          [ HostedApps.helper_refusal(ctx), state_refusal(@task.state, guards) ].compact
        end

        def perform(ctx)
          HostedApps.finish(ctx, @request, state: "failed")
          HostedApps.hold(ctx, @task, "deploy_failed", @action, cause: @params["cause"], **HostedApps.as_caller(ctx))
          @result = nil
        end
      end
    end
  end
end
