module Leverage
  module Transitions
    module Entries
      # Set app share (PRD FR-187): the owner's Share on or Share off on a
      # live app's card. It queues a set_share helper request and writes
      # app.share_set; the hosting service records the change. Refused
      # invalid_state for an action that is not Deploy a live app, and while
      # no receipt names its app or after app.removed (the re-review, N10).
      #
      # Params: id (the action), shared.
      class SetAppShare < Entry
        def load(ctx)
          @params = ctx.request.params
          @action = Action.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such action")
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
          shared = @params["shared"] == true
          HostedApps.queue_share(ctx, @task, @action, shared)
          ctx.emit("app.share_set", task: @task, subject: @action, payload: { shared: shared })
          @result = nil
        end
      end
    end
  end
end
