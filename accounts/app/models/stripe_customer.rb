# Binds a hosted account to one Stripe Customer per Stripe environment
# (ADR 0023). The account's UUID is the id the service issues (FR-022); the
# verified email is what Stripe receives for receipts.
class StripeCustomer < ApplicationRecord
  belongs_to :user

  scope :current_environment, -> { where(livemode: Billing.livemode?) }

  def self.for(user)
    current_environment.find_by(user: user)
  end

  # The caller holds the account's row lock. The idempotency key is derived
  # from the account and environment, so a retried call never makes a
  # second Customer.
  def self.ensure!(user)
    self.for(user) || begin
      environment = Billing.livemode? ? "live" : "test"
      customer = Billing.client.v1.customers.create(
        { email: user.email_address, metadata: { leverage_account_id: user.id } },
        { idempotency_key: "customer-#{user.id}-#{environment}" }
      )
      create!(user: user, livemode: Billing.livemode?, customer_id: customer.id)
    end
  end
end
