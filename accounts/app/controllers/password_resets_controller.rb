class PasswordResetsController < ApplicationController
  def new
  end

  def edit
    @token = params[:token]
  end

  def create
    email = account_fields(:password_reset, :email_address)[:email_address]
    return unless throttle("password-reset", 5)
    user = User.find_by(email_address: email)
    AccountMailRequest.enqueue(user, "recover") if user && !user.disabled_at?
    notice("If you have a Leverage account, you will receive a password reset email.")
  end

  def complete
    input = account_fields(:password_reset, :token, :password)
    return unless throttle("password-complete", 10)
    changed = User.consume_link(:recover, input[:token]) do |user|
      # A recovery link also proves control of the mailbox if a signup was
      # interrupted. This replaces any password from an unsolicited signup.
      user.update!(password: input[:password], verified_at: user.verified_at || Time.current)
      user.end_sessions!
      # The mailbox's owner: this address is not slowed down by the
      # account's sign-in backoff (SignInLimit).
      SignInLimit.known(user.email_address, request.remote_ip)
      true
    end
    return problem("This reset link is invalid or expired. Request a new password reset.") unless changed
    finish("Password reset. Sign in with your new password.")
  end
end
