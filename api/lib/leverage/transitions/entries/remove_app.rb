module Leverage
  module Transitions
    module Entries
      # Remove app (PRD FR-187): the owner takes the live app, its database
      # and its images down. It queues a remove_app helper request with
      # scope app and writes app.removed, after which Set app share and
      # Remove app are refused. Refused invalid_state for an action that is
      # not Deploy a live app, and while no receipt names its app or after
      # app.removed (the re-review, N10).
      #
      # Params: id (the action).
      class RemoveApp < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
        end

        def refusals(_ctx)
          guards = if HostedApps.deploy?(@action)
            [ "deploy_action", HostedApps.live_app?(@action) ? "app_live" : "no_live_app" ]
          else
            [ "not_deploy_action" ]
          end
          [ state_refusal(@task.state, guards) ].compact
        end

        def perform(ctx)
          HostedApps.queue_removal(ctx, @task, @action, scope: "app")
          ctx.emit("app.removed", task: @task, subject: @action, payload: {})
          @result = nil
        end
      end
    end
  end
end
