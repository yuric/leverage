module Leverage
  module Transitions
    module Entries
      # Report build unavailable (PRD FR-175): Docker is not running or not
      # installed. The task holds with build_unavailable, whose Build not
      # possible item says what to start. The build_image request stays
      # unfinished: it runs once Docker starts, and its digest closes the
      # hold. Refused invalid_state unless the call names the action's
      # unfinished build_image request while the action waits for its build,
      # or while the task is held with build_unavailable already (the
      # re-review, N6).
      #
      # Params: id (the action), helper_request_id, cause.
      class ReportBuildUnavailable < Entry
        def load(ctx)
          @params = ctx.request.params
          @action = Action.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          @request = HostedApps.deploy?(@action) &&
            HostedApps.named(@task, HostedApps::BUILD, @params["helper_request_id"], action: @action)
        end

        def refusals(ctx)
          guards = if @request && @action.state == "awaiting_build"
            [ "hosted_request_named", HostedApps.open_hold(@task, "build_unavailable") ? "held_build_unavailable" : "not_held_build_unavailable" ]
          else
            [ "hosted_request_not_named" ]
          end
          [ HostedApps.helper_refusal(ctx), state_refusal(@task.state, guards) ].compact
        end

        def perform(ctx)
          @request.update!(updated_at: ctx.at)
          HostedApps.hold(ctx, @task, "build_unavailable", @action, cause: @params["cause"], **HostedApps.as_caller(ctx))
          @result = nil
        end
      end
    end
  end
end
