module Leverage
  module Transitions
    module Entries
      # sign_in (milestone 2 plan IN-5, IN-9, IN-11, IN-18): opens a session
      # for the owner the request names. The controller has already checked
      # the password, outside the pipeline, so a wrong one is 401 and stores
      # no commands row; the password is not in the request's params. The
      # session's token is returned once, in once, and only its digest is
      # kept. Only adoption of a local installation writes a binding event.
      class SignIn < Entry
        # Opens a session for user at ctx.at and sets the entry's result and
        # once: OwnerSession, split into its token-free part and its token.
        # create_owner opens the first session the same way.
        def self.open_session(ctx, user)
          lease = ctx.request.params.fetch("lease", {})
          token = ctx.request.params["local_token"]
          if token
            # Regular online validation leaves in-flight reads on the same
            # local bearer. Only a fresh grant ever reaches this entry.
            session = Session.find_by!(id: ctx.request.params.fetch("renewing_session_id"), user_id: user.id)
            issued_at = lease.fetch("expires_at") - HostedAccount::SESSION_LIFETIME
            if session.last_used_at && session.last_used_at > issued_at + Tokens::CLOCK_TOLERANCE
              lease = lease.merge("last_used_at" => issued_at)
            end
            session.update!(lease)
          else
            # Replacing a lost bearer closes the orphaned session atomically.
            Session.where(user_id: user.id).delete_all if lease.present?
            token = Tokens.issue(:owner)
            session = Session.create!(workspace_id: user.workspace_id, user_id: user.id, token_hash: Tokens.digest(token),
              created_at: ctx.at, updated_at: ctx.at, **lease)
          end
          result = { "user_id" => user.id, "created_at" => session.created_at.utc.iso8601(6) }
          result["expires_at"] = session.expires_at.utc.iso8601(6) if session.expires_at
          [ result, { "session_token" => token } ]
        end

        def load(ctx)
          @user = User.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id)
          raise NotFound, "No such owner" unless @user
        end

        def refusals(_ctx)
          [ state_refusal(nil) ].compact
        end

        def perform(ctx)
          if ctx.request.params["hosted_account_id"]
            if @user.hosted_account_id.nil?
              @user.hosted_account_id = ctx.request.params.fetch("hosted_account_id")
              HostedAdoptionAttempt.where(workspace_id: ctx.workspace.id).delete_all
              ctx.emit("workspace.hosted_account_bound", payload: { user_id: @user.id, hosted_account_id: @user.hosted_account_id })
            end
            @user.email_address = ctx.request.params.fetch("email_address")
            @user.save! if @user.changed?
          end
          @result, @once = self.class.open_session(ctx, @user)
        end
      end
    end
  end
end
