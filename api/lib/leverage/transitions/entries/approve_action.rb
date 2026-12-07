module Leverage
  module Transitions
    module Entries
      class ApproveAction < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find(@action.task_id)
          @holds = Actions.owner_approval_holds(@action) if ctx.request.caller_kind == "owner"
        end

        def refusals(ctx)
          asked = Actions.allows?(@action, command) && approval_asked_of?(ctx)
          guards = if asked
            [ "approval_asked_of_caller", HostedApps.deploy?(@action) ? "deploy_action" : "not_deploy_action",
              *approval_guards(ctx.at) ]
          else
            [ "approval_not_asked_of_caller" ]
          end
          codes = [ state_refusal(@task.state, guards) ]
          # FR-176: only the owner approves Deploy a live app, and only the
          # image shown: the approval names its open approval item and the
          # digest (SolutionBinding, which refuses any other), since the
          # action keeps its id through rework and Edit contract. One with no
          # binding is refused with a reason (HostedApps.unbound_refusal).
          if asked && HostedApps.deploy?(@action)
            codes << "forbidden" if ctx.request.caller_kind != "owner"
            codes << HostedApps.unbound_refusal(ctx, @action)
          end
          # FR-212: only the owner approves an action an agent added.
          codes << "forbidden" if AgentActions.agent_added?(@action) && ctx.request.caller_kind != "owner"
          codes.compact
        end

        def perform(ctx)
          event = Actions.approve(ctx, @action, by: ctx.actor)
          Array(@holds).each do |hold|
            Holds.close(ctx, hold: hold, task: @task, choice: "approve")
          end
          Finishing.settle(ctx, @task.reload, by: event)
        end

        private

        def approval_asked_of?(ctx)
          case ctx.request.caller_kind
          when "owner" then @holds.any?
          when "seat" then Actions.approval_job_check(ctx, @action)&.effect == "approved"
          else false
          end
        end

        def approval_guards(at)
          return [ "approvals_pending" ] unless Actions.approvals_complete?(@task, except: @action)

          free = Finishing.builder_free?(@task, lease: :action, at: at, approving: @action)
          [ "approvals_complete", free ? "builder_free" : "builder_busy" ]
        end
      end
    end
  end
end
