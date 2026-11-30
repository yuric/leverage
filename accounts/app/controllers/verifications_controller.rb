class VerificationsController < ApplicationController
  def new
  end

  def show
    @token = params[:token]
  end

  def resend_email
    email = account_fields(:verification, :email_address)[:email_address]
    return unless throttle("verification-resend", 5, email: email)
    user = User.find_by(email_address: email)
    AccountMailRequest.enqueue(user, "verify") if user && !user.verified_at? && !user.disabled_at?
    notice("If your account is awaiting verification, you will receive an email.")
  end

  def confirm
    input = account_fields(:verification, :token, :password)
    return unless throttle("verification-confirm", 10)
    confirmed = User.consume_link(:verify, input[:token]) do |user|
      password = input[:password]
      !user.verified_at? && password.is_a?(String) && password.bytesize <= 72 && user.authenticate(password) &&
        user.update!(verified_at: Time.current)
    end
    return problem("Check your password or request a new verification email.") unless confirmed
    finish("Email verified. Sign in to Leverage.")
  end
end
