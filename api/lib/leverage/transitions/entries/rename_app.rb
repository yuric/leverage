module Leverage
  module Transitions
    module Entries
      # Rename app (PRD FR-205, HA-28): the owner's Rename on a live app's
      # card. It queues a rename_app helper request carrying the new
      # prefix, with a change sequence from Share's sequence space, and
      # writes no event: app.renamed is written when the helper reports the
      # app renamed (report_request_result, HostedApps.record_change).
      # Accepted where Share off is. Refused invalid_state for an action
      # that is not Deploy a live app, and while no receipt names its app or
      # after app.removed; refused invalid_state, with a reason, while
      # renaming is off on this server (renaming_off) and while the helper
      # still makes a change of the action (app_change_pending):
      # HostedApps.change_refusal. A prefix that is not a valid name, or
      # holds a blocked word, is answered 422 (HostedApps.prefix_problem).
      #
      # Params: id (the action), prefix, live_app_revision.
      class RenameApp < Entry
        def load(ctx)
          @params = ctx.request.params
          @action = Action.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
        end

        def refusals(ctx)
          guards = HostedApps.app_guards(@action)
          refusal = state_refusal(@task.state, guards) || HostedApps.change_refusal(ctx, @task, @action)
          return [ refusal ] if refusal

          problem = HostedApps.prefix_problem(@params["prefix"])
          raise(Invalid, problem) if problem

          []
        end

        def perform(ctx)
          HostedApps.queue_rename(ctx, @task, @action, @params["prefix"])
          @result = nil
        end
      end
    end
  end
end
