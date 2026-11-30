module V1
  module Owner
    # The owner's session (milestone 2 plan IN-5, IN-9, IN-13): sign_in_owner
    # opens one and returns its token once; sign_out_owner ends the one the
    # bearer token names.
    class SessionsController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      skip_before_action :authenticate_owner!, only: %i[create hosted]

      def show
        no_store
        render json: Leverage::Reads::OwnerSessionIdentity.call(current_caller)
      end

      # POST /v1/owner/session. The password is checked here, before the
      # pipeline: a wrong password or an unknown address is 401 and stores
      # no commands row, also for a key used before. authenticate_by spends
      # the same time on an unknown address. Wrong passwords are counted:
      # after ten inside a minute SignInThrottle compares no password, the
      # right one included, and the answer is 401 with a message that says
      # to wait. The password is left out of the request hash and of the
      # command's params (IN-9).
      def create
        raise NotFound, "Use hosted sign-in" if Leverage::HostedAccount::HOSTED

        body = Leverage::Http::RequestSchema.body!("sign_in_owner", request.raw_post)
        user = Leverage::Http::SignInThrottle.check do
          User.authenticate_by(email_address: body.fetch("email_address"), password: body.fetch("password"))
        end
        raise Unauthenticated, "The email address or the password is not right" unless user

        run_command("sign_in", params: body.except("password"), hash_without: [ "password" ], caller_kind: "owner",
          caller_id: user.id, workspace_id: user.workspace_id)
      end

      # POST /v1/owner/hosted_session. Verify before taking any database lock.
      # The setup lock serializes competing first sign-ins, including repeats.
      def hosted
        raise NotFound, "Hosted sign-in is unavailable" unless Leverage::HostedAccount::HOSTED

        no_store
        body = checked_body("exchange_hosted_session")
        key = request.headers["Idempotency-Key"]
        grant = bearer_token
        local_token = request.headers["X-Leverage-Owner-Session"]
        raise Malformed, "Use a fresh idempotency key" unless Leverage::Idempotency.valid_key?(key)
        raise Malformed, "Use a fresh idempotency key" if [ grant, local_token, body["local_password"] ].any? { |secret| secret.present? && key.include?(secret) }

        identity = Leverage::HostedAccount.redeem(grant)

        failure = User.transaction do
          Leverage::WorkspaceLock.take_setup
          owners = User.limit(2).to_a
          raise AccountMismatch, "This installation has multiple owners" if owners.size > 1

          owner = owners.first
          if owner
            binding_failure = check_binding(owner, identity, body["local_password"])
            next binding_failure if binding_failure
          end

          if local_token
            # Sign-out takes this same workspace lock. Check even repeated
            # keys before the pipeline can return an earlier command receipt.
            raise Unauthenticated unless owner

            Leverage::WorkspaceLock.take(owner.workspace_id)
            caller = Leverage::Tokens.find(local_token, kind: :owner, owner_use: :renew)
            raise Unauthenticated unless caller && caller.id == owner.id
          end
          run_command(hosted_command(owner, key), caller_kind: "owner", caller_id: owner&.id, workspace_id: owner&.workspace_id,
            hash_without: [ "local_password" ], params: { "email_address" => identity.email, "hosted_account_id" => identity.id,
              "local_token" => local_token, "renewing_session_id" => caller&.record&.id, "lease" => Leverage::Tokens.hosted_deadline })
          nil
        end
        # A wrong proof commits its retry state before returning a refusal.
        raise failure if failure
      rescue Leverage::HostedAccount::InvalidToken
        raise Unauthenticated
      rescue Leverage::HostedAccount::Unavailable
        raise ServiceUnavailable, "Hosted sign-in service unavailable"
      end

      # The Mac's clock may step independently of the VM's. A paused
      # lease keeps its bearer and deadline until the clocks agree again.
      def set_clock
        raise NotFound unless Leverage::HostedAccount::HOSTED

        body = checked_body("set_owner_clock")
        run_command("set_owner_clock", params: body.merge("session_id" => current_session.id))
      rescue Leverage::Transitions::Entries::SignOut::SessionEnded
        raise Unauthenticated
      end

      # POST /v1/owner/session/sign-out. A session another sign-out ended
      # first is 401, like the repeat of this call's key.
      def sign_out
        Leverage::Http::RequestSchema.body!("sign_out_owner", request.raw_post)
        run_command("sign_out", params: { "session_id" => current_session.id })
      rescue Leverage::Transitions::Entries::SignOut::SessionEnded
        raise Unauthenticated
      end

      private

      def check_binding(owner, identity, password)
        if owner.hosted_account_id
          raise AccountMismatch, "This workspace belongs to a different account" unless owner.hosted_account_id == identity.id
          return
        end

        return LocalPasswordRequired.new("Enter the earlier local password for this workspace") if password.to_s.empty?

        Leverage::WorkspaceLock.take(owner.workspace_id)
        attempts = HostedAdoptionAttempt.find_or_initialize_by(workspace_id: owner.workspace_id, hosted_account_id: identity.id)
        retry_after = attempts.retry_after(Time.current)
        return LocalPasswordRateLimited.new(retry_after) if retry_after.positive?
        return if owner.authenticate(password)

        attempts.record_failure!(Time.current)
        LocalPasswordRequired.new("The earlier local password is incorrect")
      end

      # On a retry, keep the original setup command name in the receipt.
      def hosted_command(owner, key)
        return "create_owner" unless owner
        return "create_owner" if Command.exists?(caller_kind: "owner", caller_id: owner.id, key: key, command: "create_owner")

        "sign_in"
      end
    end
  end
end
