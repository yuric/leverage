module Leverage
  module Transitions
    module Entries
      # Start action. A builder announces the start of an approved action it
      # carries out; the helper, acting as the app, announces the start of
      # Deploy a live app with the push grant the hosting service issued,
      # which action.started records (FR-177, FR-178). A builder's start of a
      # deploy is refused forbidden (FR-179). The helper's start names the
      # action's current unfinished deploy_app request, which carries the
      # approved digest; a deploy already started starts again only after
      # Retry deploy (deploy_retried, FR-180). Every open hold refuses it
      # on_hold, and a held start of a deploy gives its request back: it
      # fails, and the server asks again when the last hold closes (the
      # re-review, N7).
      #
      # While the agent actions switch is on, an action with a condition
      # (FR-212) needs the builder's evidence, an https link or a note, else
      # 422 invalid; it is kept on the action as the builder's own report,
      # out of the event log. While it is off the call takes no body.
      #
      # Params: the builder's id (the task), aid (the action) and evidence;
      # the helper's id (the action), helper_request_id and grant_id.
      class StartAction < Entry
        def load(ctx)
          @helper = ctx.request.caller_kind == "helper"
          @helper ? load_for_helper(ctx) : load_for_builder(ctx)
        end

        def refusals(ctx)
          @helper ? helper_refusals : builder_refusals(ctx)
        end

        def refused(ctx, refusal)
          return unless @helper && refusal.code == "on_hold" && @request

          HostedApps.finish(ctx, @request, state: "failed")
        end

        def perform(ctx)
          if @helper
            @request.update!(updated_at: ctx.at)
            Actions.start(ctx, @action, grant_id: ctx.request.params["grant_id"])
          else
            @task.update!(resume_pending_since: nil) if @task.resume_pending_since
            Actions.start(ctx, @action, evidence: @evidence)
          end
        end

        private

        def load_for_builder(ctx)
          @seat = Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such seat")
          @task = Task.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such task")
          @action = Action.find_by(id: ctx.request.params["aid"], task_id: @task.id, workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          # FR-212: while the switch is on, an action with a condition starts
          # only with the builder's evidence that it holds.
          @evidence = AgentActions.start_evidence!(@action, ctx.request.params["evidence"])
        end

        def load_for_helper(ctx)
          @action = Action.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such action")
          @task = Task.find_by!(id: @action.task_id, workspace_id: ctx.workspace.id)
          return unless HostedApps.deploy?(@action)

          request = HostedApps.named(@task, HostedApps::DEPLOY_APP, ctx.request.params["helper_request_id"], action: @action)
          @request = request if request && request.params["image_digest"] == @action.image_digest
        end

        def builder_refusals(_ctx)
          codes = Eligibility.task_refusals(@task, @seat)
          codes << (HostedApps.deploy?(@action) ? "forbidden" : state_refusal(@task.state, [ "not_deploy_action", builder_start_guard ]))
          codes << "invalid_state" unless Actions.allows?(@action, command)
          codes << "on_hold" if Eligibility.on_hold?(@task)
          codes << { missing: "briefing_not_acknowledged", changed: "briefing_changed" }[
            Briefing.acknowledgement(@task, seat: @seat)]
          codes.compact
        end

        def builder_start_guard
          if @action.state == "started" && Event.where(workspace_id: @task.workspace_id, task_id: @task.id,
            type: "action.started", subject_id: @action.id).where("round < ?", @task.round).exists?
            return "carried_action_start"
          end

          "ordinary_action_start"
        end

        def helper_refusals
          return [ "forbidden" ] unless HostedApps.deploy?(@action)

          started = HostedApps.start_guard(@action)
          guards = [ "deploy_action", started ].compact
          guards << (@request ? "hosted_request_named" : "hosted_request_not_named") if %w[deploy_not_started deploy_retried].include?(started)
          codes = [ state_refusal(@task.state, guards) ]
          codes << "on_hold" if Eligibility.on_hold?(@task)
          codes.compact
        end
      end
    end
  end
end
