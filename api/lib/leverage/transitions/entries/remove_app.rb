module Leverage
  module Transitions
    module Entries
      # Remove app (PRD FR-187): the owner takes the live app, its database
      # and its images down. It queues a remove_app helper request with
      # scope app and writes no event: app.removed is written when the
      # helper reports the app taken down (report_request_result), after
      # which Set app share and Remove app are refused. A started deploy
      # held with deploy_failed whose receipt was never accepted
      # (app_unrecorded, FR-178) gets a removal of scope deploy instead,
      # with its grant, so an app the hosting service created is not
      # stranded. Refused invalid_state for an action that is not Deploy a
      # live app, and while no receipt names its app or after app.removed
      # (the re-review, N10). A deploy waived or cancelled after it started
      # whose teardown failed (teardown_failed, gate 10) gets that teardown
      # again, scope deploy with its grant, or scope app for one that never
      # started: Try again on its Live app change failed item; the item
      # resolves when the helper reports it done. Refused invalid_state,
      # with a reason, while the helper still makes a change of the action
      # (app_change_pending), and when it names no card revision, the app
      # is live and the action once offered the removal of one deploy's
      # grant (whole_app_removal_unseen): HostedApps.change_refusal. On a
      # cancelled task it removes a live app as in Finishing and Done.
      #
      # Params: id (the action), live_app_revision (optional).
      class RemoveApp < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
        end

        def refusals(ctx)
          guards = HostedApps.app_guards(@action)
          @guard = guards.last
          [ state_refusal(@task.state, guards) || HostedApps.change_refusal(ctx, @task, @action, @guard) ].compact
        end

        def perform(ctx)
          if @guard == "app_unrecorded"
            HostedApps.queue_removal(ctx, @task, @action, scope: "deploy", grant_id: @action.grant_id)
          elsif @guard == "teardown_failed"
            HostedApps.queue_removal(ctx, @task, @action, **HostedApps.teardown_scope(@action))
          else
            HostedApps.queue_removal(ctx, @task, @action, scope: "app")
          end
          @result = nil
        end
      end
    end
  end
end
