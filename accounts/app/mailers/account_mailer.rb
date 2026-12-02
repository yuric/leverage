class AccountMailer < ActionMailer::Base
  default from: -> { ENV.fetch("ACCOUNTS_MAIL_FROM", "accounts@ageoflever.com") }

  after_action { message.smtp_envelope_from = message.from.first }

  def verify(user)
    @link = verification_url(token: user.generate_token_for(:verify))
    mail(to: user.email_address, subject: "Verify your Leverage email")
  end

  def recover(user)
    @link = edit_password_reset_url(token: user.generate_token_for(:recover))
    mail(to: user.email_address, subject: "Reset your Leverage password")
  end

  # The account no longer exists, so this message carries only its address.
  def deleted(email_address, by_admin: false)
    @by_admin = by_admin
    mail(to: email_address, subject: "Your Leverage account is deleted")
  end

  def email_changed(old_address)
    mail(to: old_address, subject: "Your Leverage account email has changed")
  end
end
