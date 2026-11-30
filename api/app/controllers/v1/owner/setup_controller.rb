module V1
  module Owner
    # The first sign-in of an installation (milestone 2 plan IN-2, IN-9):
    # get_setup_state says whether the owner exists, and create_owner makes
    # the workspace, the owner and a session. Both are public: no sign-in
    # exists yet. The API listens on loopback only, and in production it
    # answers only a request addressed to loopback (config.hosts), so a web
    # page that rebinds its name to 127.0.0.1 cannot reach this.
    class SetupController < ApplicationController
      include RunsCommands

      before_action { raise NotFound, "Use hosted sign-in" if Leverage::HostedAccount::HOSTED }

      # GET /v1/owner/setup
      def show
        render json: Leverage::Reads::SetupState.call
      end

      # POST /v1/owner/setup. The commands row is the owner's; a repeat of
      # the key is recognised only for the owner the email address and the
      # password sign in, so a repeat never tells anyone else that the key
      # was used. Anything else, once an owner exists, is 404 (IN-2). The
      # request hash leaves the password out (IN-9).
      def create
        body = Leverage::Http::RequestSchema.body!("create_owner", request.raw_post)
        owner = signed_in_owner(body)
        run_command("create_owner", params: body, hash_without: [ "password" ], caller_kind: "owner",
          caller_id: owner&.id, workspace_id: nil)
      end

      private

      # The owner the body's email address and password sign in, or nil.
      # Before an owner exists there is nobody to sign in and no password
      # is compared. Once one exists the comparison is a sign-in attempt
      # like any other: a wrong password is counted with sign-in's
      # (SignInThrottle), and while sign-in is refused none is compared, so
      # the call is answered as a stranger's (404), also for the owner's
      # own repeat.
      def signed_in_owner(body)
        return nil unless User.exists?

        Leverage::Http::SignInThrottle.check do
          User.authenticate_by(email_address: body.fetch("email_address"), password: body.fetch("password"))
        end
      rescue Leverage::Http::SignInThrottle::Blocked
        nil
      end
    end
  end
end
