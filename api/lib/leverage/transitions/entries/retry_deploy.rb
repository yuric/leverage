module Leverage
  module Transitions
    module Entries
      # Retry deploy (PRD FR-180): the owner's Try again on Deploy failed.
      # The earlier unfinished deploy_app request is superseded and the hold
      # closes; when that leaves the task with no hold, the same approved
      # digest is asked for again under the same approval
      # (HostedApps.after_holds_lifted). A started deploy stays started: the
      # helper's next Start action, with its new grant, is deploy_retried.
      #
      # Params: id (the action).
      class RetryDeploy < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          @hold = Actions.holds_for(@action, "deploy_failed").first
        end

        def refusals(_ctx)
          held = @hold && !HostedApps.replacing_image?(@hold) && %w[approved started].include?(@action.state)
          [ state_refusal(@task.state, [ held ? "held_deploy_failed" : "not_held_deploy_failed" ]) ].compact
        end

        def perform(ctx)
          HostedApps.withdraw(ctx, @task, HostedApps::DEPLOY_APP, action: @action)
          Holds.close(ctx, hold: @hold, task: @task, choice: "try_again")
          @result = nil
        end
      end
    end
  end
end
