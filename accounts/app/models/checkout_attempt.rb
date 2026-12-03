# One Stripe Checkout Session the owner opened for a plan (FR-009 to
# FR-011), with the Price it was opened at; a row the previous release
# wrote has no Price. A partial unique index allows one open attempt per
# owner.
class CheckoutAttempt < ApplicationRecord
  belongs_to :user

  scope :current_environment, -> { where(livemode: Billing.livemode?) }

  def self.open_for(user)
    current_environment.find_by(user: user, status: "open")
  end

  def idempotency_key(action = "create")
    "checkout-attempt-#{id}-#{action}"
  end
end
