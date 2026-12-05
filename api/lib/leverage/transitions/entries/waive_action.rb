module Leverage
  module Transitions
    module Entries
      # The action writer withdraws the action's checks and approval job.
      # The entry resolves the holds the waive answers (SM-10 and SM-11).
      #
      # Deploy a live app (FR-173, FR-175, FR-180): In review, Waive answers
      # only Work snapshot failed, and the review goes on with the work
      # folder; a deploy taken up before a Return for rework asks for its
      # reserved app's removal there too. In Finishing, waiving a deploy also closes its
      # build_unavailable or deploy_failed hold and fails its unfinished
      # requests; waiving a started one asks the helper to take down only
      # what that deploy created, scoped to its recorded grant even after
      # rework. Without a recorded grant it removes only a reservation
      # for which the helper took up the deploy request (FR-180).
      class WaiveAction < Entry
        HOLDS = (%w[action_stopped action_unconfirmed] + HostedApps::HOLD_REASONS).freeze

        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          if Timers.apply_task_timers(ctx, [ @task ]).any?
            @action.reload
            @task.reload
          end
        end

        def refusals(_ctx)
          return [ state_refusal(@task.state, in_review_guards) ].compact if @task.state == "in_review"

          if HostedApps.deploy?(@action) && HostedApps.replacing_image?(HostedApps.open_hold(@task, "deploy_failed"))
            return [ state_refusal(@task.state, [ "approved_image_unavailable" ]) ].compact
          end
          guards = if Actions.owner_approval_holds(@action).any?
            [ "held_owner_approval" ]
          elsif waivable?
            [ "not_held_owner_approval", "not_last_open_action", "approvals_pending" ]
          else
            []
          end
          [ state_refusal(@task.state, guards + [ "approved_image_available" ]) ].compact
        end

        def perform(ctx)
          @result = nil
          return waive_in_review(ctx) if @task.state == "in_review"

          last = Actions.last_open?(@action)
          teardown = HostedApps.teardown_of(@task, @action)
          HostedApps.withdraw(ctx, @task, [ HostedApps::BUILD, HostedApps::DEPLOY_APP ], action: @action) if HostedApps.deploy?(@action)
          waived = Actions.waive(ctx, @action)
          Finishing.settle(ctx, @task, by: waived) if last
          answered_holds.each { |hold| Holds.close(ctx, hold: hold, task: @task, choice: "waive") }
          Actions.action_check_error_holds(@action).each { |hold| Holds.close(ctx, hold: hold, task: @task) }
          Finishing.settle(ctx, @task, by: waived) unless last
          HostedApps.tear_down(ctx, @task, @action, teardown)
        end

        private

        def in_review_guards
          held = HostedApps.open_hold(@task, "snapshot_failed")
          return [ "not_held_snapshot_failed" ] unless held

          [ "held_snapshot_failed", HostedApps.deploy?(@action) && @action.state == "contracted" ? "deploy_action" : "not_deploy_action" ]
        end

        # A deploy returned for rework after the helper took up its
        # deploy_app request may hold a reservation or a prior grant (teardown_of).
        def waive_in_review(ctx)
          teardown = HostedApps.teardown_of(@task, @action)
          HostedApps.withdraw(ctx, @task, HostedApps::SNAPSHOT)
          Actions.waive(ctx, @action)
          Holds.close(ctx, hold: HostedApps.open_hold(@task, "snapshot_failed"), task: @task, choice: "waive")
          HostedApps.tear_down(ctx, @task, @action, teardown)
        end

        def waivable?
          Contract.state_machine.dig("action_machine", "transitions").any? do |move|
            move.fetch("commands").include?(command) && move.fetch("from").include?(@action.state)
          end
        end

        def answered_holds
          open = Holds.open_holds(@task).select { |hold| HOLDS.include?(hold.reason) }
          facts = InboxItem.where(workspace_id: @task.workspace_id, hold_id: open.map(&:id), state: "open").pluck(:hold_id, :facts).to_h
          open.select do |hold|
            item = facts.fetch(hold.id, {})
            hold.action_id == @action.id || item["action_id"] == @action.id || Array(item["action_ids"]).include?(@action.id)
          end
        end
      end
    end
  end
end
