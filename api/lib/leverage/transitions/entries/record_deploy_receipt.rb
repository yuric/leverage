module Leverage
  module Transitions
    module Entries
      # Record deploy receipt (PRD FR-178): the helper hands the server the
      # hosting service's signed receipt. One that passes every check
      # (HostedApps.receipt_guard) finishes the deploy_app request, stores
      # the app's address, closes a deploy_failed hold and reports the
      # action done with the app as actor, and the task is Done when it was
      # the last open action. One that fails holds the task with
      # deploy_failed (cause receipt_invalid), unless it is held so already.
      # A receipt for a grant an earlier start recorded is refused
      # invalid_state and opens no hold (the re-review, N9), and so is one
      # for an action that is not an open Deploy a live app: waived, revoked
      # or done already, or another kind (deploy_not_open).
      #
      # Params: id (the action), receipt (DeployReceipt).
      class RecordDeployReceipt < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          @receipt = ctx.request.params["receipt"].to_h
        end

        def refusals(ctx)
          @guard = HostedApps.receipt_guard(@action, @task, @receipt, at: ctx.at)
          guards = [ @guard ]
          guards << (Actions.last_open?(@action) ? "last_open_action" : "not_last_open_action") if @guard == "receipt_valid"
          [ HostedApps.helper_refusal(ctx), state_refusal(@task.state, guards) ].compact
        end

        def perform(ctx)
          @result = nil
          return invalid(ctx) unless @guard == "receipt_valid"

          last = @row.fetch("to") == "done"
          HostedApps.unfinished(@task, HostedApps::DEPLOY_APP, action: @action).each { |request| HostedApps.finish(ctx, request) }
          Actions.report_done(ctx, @action, command: "record_deploy_receipt", fields: { app_address: @receipt["address"] })
          held = HostedApps.open_hold(@task, "deploy_failed")
          Holds.close(ctx, hold: held, task: @task) if held
          return unless last

          Leases.end_lease(ctx, @task)
          @task.update!(state: "done", holder_seat_id: nil, resume_pending_since: nil)
          ctx.emit("task.done", task: @task, payload: {})
          Questions.withdraw_jobs(ctx, @task)
        end

        private

        def invalid(ctx)
          return if HostedApps.open_hold(@task, "deploy_failed")

          HostedApps.hold(ctx, @task, "deploy_failed", @action, cause: "receipt_invalid", **HostedApps.as_caller(ctx))
        end
      end
    end
  end
end
