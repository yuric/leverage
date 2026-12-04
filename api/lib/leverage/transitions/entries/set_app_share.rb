module Leverage
  module Transitions
    module Entries
      # Set app share (PRD FR-187): the owner's Share on or Share off on a
      # live app's card. It queues a set_share helper request and writes no
      # event: app.share_set is written when the helper reports the change
      # made (report_request_result, HostedApps.record_change). Refused
      # invalid_state for an action that is not Deploy a live app, and while
      # no receipt names its app or after app.removed (the re-review, N10).
      # Refused invalid_state, with a reason, while the helper still makes a
      # change of the action (app_change_pending), and for Share on once
      # the task is cancelled (share_on_cancelled_task), where Share off is
      # still accepted: HostedApps.change_refusal.
      #
      # Params: id (the action), shared, live_app_revision (optional).
      class SetAppShare < Entry
        def load(ctx)
          @params = ctx.request.params
          @action = Action.find_by(id: @params["id"], workspace_id: ctx.workspace.id) || raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
        end

        def refusals(ctx)
          guards = HostedApps.app_guards(@action)
          [ state_refusal(@task.state, guards) || HostedApps.change_refusal(ctx, @task, @action, guards.last) ].compact
        end

        def perform(ctx)
          HostedApps.queue_share(ctx, @task, @action, @params["shared"] == true)
          @result = nil
        end
      end
    end
  end
end
