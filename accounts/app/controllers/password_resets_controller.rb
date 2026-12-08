class PasswordResetsController < ApplicationController
  include PasswordLimits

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
    reset = nil
    changed = User.consume_link(:recover, input[:token]) do |user|
      # A recovery link also proves control of the mailbox if a signup was
      # interrupted. This replaces any password from an unsolicited signup.
      user.update!(password: input[:password], verified_at: user.verified_at || Time.current)
      user.end_sessions!
      reset = user
      true
    end
    return problem("This reset link is invalid or expired. Request a new password reset.") unless changed

    # A completed reset proves control of the mailbox (ADR 0050): it issues
    # this client a device token, which the new password's salt keeps valid
    # while ending every earlier one, and ends the account's window of
    # wrong passwords, so the owner can sign in on another device at once.
    RequestLimit.clear!(ACCOUNT_SCOPE, reset.email_address)
    device_token = issue_device_token(reset)
    return render json: { message: "Password reset. Sign in with your new password.", device_token: device_token } if native_request?
    finish("Password reset. Sign in with your new password.")
  end
end
