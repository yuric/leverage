module Leverage
  module Transitions
    module Entries
      # Retry build (PRD FR-175): the owner's Try again on Build not
      # possible. The hold closes, the earlier unfinished build_image request
      # is superseded, and a new one is queued.
      #
      # Params: id (the action).
      class RetryBuild < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          @hold = Actions.holds_for(@action, "build_unavailable").first
        end

        def refusals(_ctx)
          held = @hold && @action.state == "awaiting_build"
          [ state_refusal(@task.state, [ held ? "held_build_unavailable" : "not_held_build_unavailable" ]) ].compact
        end

        def perform(ctx)
          HostedApps.withdraw(ctx, @task, HostedApps::BUILD, action: @action)
          Holds.close(ctx, hold: @hold, task: @task, choice: "try_again")
          HostedApps.queue_build(ctx, @task, @action)
          @result = nil
        end
      end
    end
  end
end
