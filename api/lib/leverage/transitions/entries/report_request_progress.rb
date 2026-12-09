module Leverage
  module Transitions
    module Entries
      # report_request_progress (milestone 2 plan IN-23): one check's state
      # while a run_add_checks, verify or open_sign_in (Sign in again,
      # milestone 3 plan MA-17) request runs. helper_requests.
      # progress keeps each check's latest report, in the order the checks
      # were first reported, and updated_at becomes the command's time, which
      # the app's long poll on get_helper_request compares. No event: the
      # outcome is report_request_result's.
      #
      # What the schema cannot say is 422 invalid: a failure code is set
      # exactly when the check failed, an optional diagnostic detail goes
      # only with a failed post-sign-in check (test_prompt or token_works),
      # and an install offer only on tool_installed while it waits for the
      # owner or after it failed. A request of another kind, or one that has
      # finished or failed, is invalid_state; an unknown one 404.
      #
      # Params: "id" (the request), "check", "state", "failure",
      # "install", optional "detail".
      #
      # Hosted apps (the re-review, N3): a snapshot_work, build_image,
      # deploy_app, set_share or remove_app request takes the step the
      # helper is on (HostedRequestProgress), at least every 30 seconds
      # while it works. It replaces the request's progress and its
      # updated_at, which resets hosted_request_timeout, so that the 120
      # seconds measure silence, not how long a removal takes (FR-187). A
      # step of another request kind, or a check of a hosted request, is
      # 422 invalid. A rename_app request's step is refused invalid_state
      # while renaming is off (FR-205, HA-28): the helper reports it, and
      # has it accepted, as its last step before each call to the hosting
      # service, so no rename whose step comes after renaming is turned
      # off is made. A step accepted just before can still reach the
      # hosting service, also through the helper's resend of that call.
      #
      # Params of a hosted request: "id" and "step".
      class ReportRequestProgress < Entry
        KINDS = %w[run_add_checks verify open_sign_in].freeze
        UNFINISHED = %w[queued picked_up].freeze
        INSTALL_STATES = %w[waiting_for_install failed].freeze
        DETAIL_CHECKS = %w[test_prompt token_works].freeze
        STEPS = { HostedApps::SNAPSHOT => %w[snapshot], HostedApps::BUILD => %w[build],
                  HostedApps::DEPLOY_APP => %w[upload start_database health_check],
                  HostedApps::SET_SHARE => %w[share], HostedApps::REMOVE_APP => %w[remove],
                  HostedApps::RENAME_APP => %w[rename] }.freeze

        def load(ctx)
          params = ctx.request.params
          @request = HelperRequest.find_by(id: params["id"], workspace_id: ctx.workspace.id)
          raise NotFound, "No such helper request" unless @request

          if STEPS.key?(@request.kind)
            @step = params["step"]
            raise Invalid, "A #{@request.kind} request reports one of its steps" unless STEPS.fetch(@request.kind).include?(@step)
          else
            raise Invalid, "Only a hosted apps request reports a step" if params.key?("step")

            @entry = params.slice("check", "state", "failure", "install", "detail")
            check_entry
          end
        end

        def refusals(_ctx)
          causes = [ state_refusal(nil) ]
          known = KINDS.include?(@request.kind) || STEPS.key?(@request.kind)
          causes << Refusal.new(code: "invalid_state") unless known && UNFINISHED.include?(@request.state)
          if @request.kind == HostedApps::RENAME_APP && !HostedApps.renames_enabled?
            causes << Refusal.new(code: "invalid_state", reason: HostedApps::RENAMING_OFF)
          end
          causes.compact
        end

        def perform(ctx)
          if @step
            @request.update!(progress: [ { "step" => @step } ], updated_at: ctx.at)
            @result = {}
            return
          end

          progress = @request.progress.dup
          index = progress.index { |entry| entry["check"] == @entry["check"] }
          index ? progress[index] = @entry : progress << @entry
          @request.update!(progress: progress, updated_at: ctx.at)
          @result = {}
        end

        private

        def check_entry
          failed = @entry["state"] == "failed"
          raise Invalid, "A failure code goes with a failed check only" if failed != !@entry["failure"].nil?
          unless @entry["detail"].nil?
            allowed = failed && DETAIL_CHECKS.include?(@entry["check"])
            raise Invalid, "A failure detail goes with a failed post-sign-in check only" unless allowed
          end
          return if @entry["install"].nil?
          return if @entry["check"] == "tool_installed" && INSTALL_STATES.include?(@entry["state"])

          raise Invalid, "An install offer belongs to tool_installed while it waits or after it failed"
        end
      end
    end
  end
end
