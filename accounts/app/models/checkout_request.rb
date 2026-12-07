# A Checkout Session the service is about to ask Stripe for, or has asked
# for without learning the answer (FR-011, ADR 0023). It is committed
# before the request leaves and holds the exact parameters, so asking again
# sends the same request with the same idempotency key; a plan choice does
# not send one whose Price the plan has left (Billing::Checkout). One per
# owner and Stripe environment. No Stripe
# page of a request's session has reached the owner: the URL is answered
# only once the session is recorded as a CheckoutAttempt.
class CheckoutRequest < ApplicationRecord
  # The only methods Checkout offers; Apple Pay and Google Pay come through card.
  ALLOWED_PAYMENT_METHOD_TYPES = %w[card link].freeze

  belongs_to :user

  scope :current_environment, -> { where(livemode: Billing.livemode?) }

  def self.pending_for(user)
    current_environment.find_by(user: user)
  end

  # Commits to asking Stripe for a session of the plan at its Price now.
  # The caller holds the account's row lock.
  def self.place!(user, plan, customer)
    id = SecureRandom.uuid
    create!(id: id, user: user, livemode: Billing.livemode?, plan: plan, params: {
      mode: "subscription",
      # An upper bound: Checkout offers only the methods in this list that
      # the Dashboard's payment method configuration also enables. The
      # pinned API version refuses payment_method_types on create.
      allowed_payment_method_types: ALLOWED_PAYMENT_METHOD_TYPES,
      customer: customer.customer_id,
      customer_update: { address: "auto" },
      client_reference_id: user.id,
      line_items: [{ price: Billing.price_for(plan), quantity: 1 }],
      automatic_tax: { enabled: true },
      # leverage_checkout_request finds the session in Stripe's list.
      metadata: { leverage_account_id: user.id, plan: plan, leverage_checkout_request: id },
      subscription_data: { metadata: { leverage_account_id: user.id, plan: plan } },
      success_url: Billing.return_url,
      cancel_url: Billing.return_url
    })
  end

  def idempotency_key
    "checkout-request-#{id}"
  end
end
