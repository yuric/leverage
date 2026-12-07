module Leverage
  module Transitions
    module Entries
      # Stop action: the owner, or the orchestrator through its approval
      # job. Deploy a live app is stopped by the owner from its Approval
      # item, or by the helper, acting as the app, before Start action: a
      # failed build or a changed snapshot (naming its build_image request)
      # or a refused push grant (naming its deploy_app request); the named
      # request fails. A started deploy is not stopped (FR-180, the
      # re-review, N15), and the orchestrator never decides one (FR-176).
      #
      # Params: id (the action); for the helper also helper_request_id and
      # cause; for the orchestrator job_id.
      class StopAction < Entry
        def load(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find(@action.task_id)
          @helper = ctx.request.caller_kind == "helper"
          return unless @helper && HostedApps.deploy?(@action)

          kind = @action.state == "approved" ? HostedApps::DEPLOY_APP : HostedApps::BUILD
          @request = HostedApps.named(@task, kind, ctx.request.params["helper_request_id"], action: @action)
        end

        def refusals(ctx)
          return deploy_refusals(ctx) if HostedApps.deploy?(@action)
          return [ "forbidden" ] if @helper
          # FR-212: no seat decides an action an agent added.
          return [ "forbidden" ] if AgentActions.agent_added?(@action) && ctx.request.caller_kind != "owner"

          if @action.state == "requested" && ctx.request.caller_kind == "seat"
            @approval_check = Actions.approval_job_check(ctx, @action)
          end
          asked = ctx.request.caller_kind == "owner" || @approval_check&.effect == "stopped"
          allowed = asked && Actions.allows?(@action, command)
          [ state_refusal(@task.state, [ "not_deploy_action" ]), ("invalid_state" unless allowed) ].compact
        end

        def perform(ctx)
          HostedApps.finish(ctx, @request, state: "failed") if @request
          Actions.stop(ctx, @action, by: ctx.actor, approval_job_id: (ctx.request.params["job_id"] if @approval_check))
          # The Live app card names why the helper stopped it (FR-180, FR-181).
          Actions.holds_for(@action, "action_stopped").last&.update!(detail: ctx.request.params["cause"]) if @helper
        end

        private

        def deploy_refusals(ctx)
          return [ "forbidden" ] unless @helper || ctx.request.caller_kind == "owner"

          started = HostedApps.start_guard(@action)
          guards = [ "deploy_action", started ].compact
          named = !@helper || @request.present?
          guards << (named ? "hosted_request_named" : "hosted_request_not_named") if %w[deploy_not_approved deploy_not_started].include?(started)
          allowed = Actions.allows?(@action, command)
          # The owner stops a deploy from its Approval item only, naming the
          # item and the digest shown (SolutionBinding), so a Stop shown
          # for an earlier image never stops the next one. One with no
          # binding, as an earlier Mac's Live app card sends, is refused
          # with a reason (HostedApps.unbound_refusal).
          allowed &&= Actions.owner_approval_holds(@action).any? unless @helper
          unbound = HostedApps.unbound_refusal(ctx, @action) if allowed && !@helper
          [ state_refusal(@task.state, guards), ("invalid_state" unless allowed), unbound ].compact
        end
      end
    end
  end
end
