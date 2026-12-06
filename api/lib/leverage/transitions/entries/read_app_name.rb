module Leverage
  module Transitions
    module Entries
      # Read app name (PRD FR-205): the Live app card read an address other
      # than the one recorded, so it asks the helper to read the app's name
      # from the hosting service. It queues a read_app_name helper request
      # and writes no event; when the helper reports a name whose address
      # is not the one recorded, report_request_result writes app.renamed
      # naming who renamed it (HostedApps.record_name_read). Accepted where
      # Rename app is, also while renaming is off, since an admin can
      # rename an app; refused invalid_state, with a reason, while the
      # helper still makes a change of the action (app_change_pending).
      #
      # Params: id (the action), live_app_revision.
      class ReadAppName < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
        end

        def refusals(ctx)
          guards = HostedApps.app_guards(@action)
          [ state_refusal(@task.state, guards) || HostedApps.change_refusal(ctx, @task, @action) ].compact
        end

        def perform(ctx)
          HostedApps.queue_name_read(ctx, @task, @action)
          @result = nil
        end
      end
    end
  end
end
