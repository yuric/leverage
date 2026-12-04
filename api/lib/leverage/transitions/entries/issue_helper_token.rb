module Leverage
  module Transitions
    module Entries
      # issue_helper_token (PRD L991; milestone 2 plan IN-11, IN-17, IN-18,
      # IN-30): the owner's app issues the helper a new token each time it
      # starts the helper. The workspace has one helper row: the first issue
      # makes it, each later one gives it the new name and the new token's
      # digest, which ends the previous token. The token is returned once,
      # in once, and never stored.
      #
      # It is also the point where the server and the Mac are brought back
      # in step (IN-30), in the same transaction: every unfinished helper
      # request fails (an unfinished token loses its row, while a login
      # can be retried), except for a current automatic start the new helper can
      # pick up and a remove_app request, which is queued again (FR-180,
      # FR-187). A set_share request that fails so opens Live app change
      # failed, as any failed change does. Every seat still marked running is treated as stopped
      # (SeatRuns.run_stopped: its token ends and a review it holds is
      # released, written as the app with this command's key), and
      # start_seat is queued for wanted seats outside error recovery.
      #
      # Params: "name".
      class IssueHelperToken < Entry
        UNFINISHED = %w[queued picked_up].freeze

        # The result of a request failed by a new helper token: no check ran
        # under the new helper and nothing was reported.
        FAILED_RESULT = { "outcome" => "failed", "checks" => [], "tool_version" => nil, "plan" => nil,
                          "account_email" => nil }.freeze

        def load(ctx)
          @name = ctx.request.params["name"]
          raise Invalid, "The helper needs a name" unless @name.is_a?(String) && !@name.empty?
        end

        def refusals(_ctx) = [ state_refusal(nil) ].compact

        def perform(ctx)
          token = Tokens.issue(:helper)
          helper = issue(ctx, token)
          fail_unfinished_requests(ctx)
          # The earlier helper's token has ended: it makes no more changes.
          HostedApps.acknowledge_changes(ctx, FAILED_RESULT)
          SeatRuns.reconcile(ctx)
          @result = { "helper_id" => helper.id }
          @once = { "helper_token" => token }
        end

        private

        def issue(ctx, token)
          helper = Helper.find_by(workspace_id: ctx.workspace.id)
          if helper
            helper.update!(name: @name, token_hash: Tokens.digest(token), last_reported_at: nil)
            helper
          else
            Helper.create!(workspace_id: ctx.workspace.id, name: @name, token_hash: Tokens.digest(token))
          end
        end

        def fail_unfinished_requests(ctx)
          HelperRequest.where(workspace_id: ctx.workspace.id, state: UNFINISHED).order(:requested_at).each do |request|
            next if SeatRestarts.requeue(ctx, request)
            next requeue_removal(ctx, request) if request.kind == HostedApps::REMOVE_APP

            request.update!(state: "failed", finished_at: ctx.at, result: FAILED_RESULT, updated_at: ctx.at)
            # FR-187: a Share the earlier helper did not finish is a
            # change that failed, and says so in Needs you.
            next HostedApps.record_change(ctx, request, finished: false) if request.kind == HostedApps::SET_SHARE
            next unless request.kind == "run_add_checks" && request.credential_id

            # Token inputs are lost on restart. Login setup remains recoverable.
            Credential.tokens.where(id: request.credential_id, workspace_id: ctx.workspace.id, last_verified_at: nil).delete_all
          end
        end

        # A removal may be the only one a Waive or a Cancel asked for, and
        # asking the hosting service for it again is harmless: the new
        # helper takes it up from the start, with no step reported yet.
        def requeue_removal(ctx, request)
          request.update!(state: "queued", picked_up_at: nil, progress: [], updated_at: ctx.at)
        end
      end
    end
  end
end
