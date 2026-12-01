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
end
