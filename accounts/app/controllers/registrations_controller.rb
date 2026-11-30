class RegistrationsController < ApplicationController
  def new
  end

  def create
    input = account_fields(:registration, :email_address, :password)
    return unless throttle("registration", 5)
    User.register!(input)
    notice("Check your email to verify your account. If you already have an account, sign in or reset your password.")
  end
end
