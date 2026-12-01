module Billing
  # The amount of an active subscription's next payment (FR-012), from
  # Stripe's preview of its next invoice: tax, any proration of a plan
  # change and any credit included. It is read for each state read and not
  # stored. When Stripe cannot answer, the state read leaves it out.
  module NextPayment
    def self.for(user, subscription)
      return unless Billing.configured?

      customer = StripeCustomer.for(user)
      return unless customer

      preview = Billing.client.v1.invoices.create_preview({ customer: customer.customer_id,
        subscription: subscription.stripe_subscription_id })
      { amount_cents: preview.amount_due, currency: preview.currency }
    rescue Stripe::StripeError => error
      Rails.logger.warn("Stripe preview failed (#{error.class.name}, request #{error.request_id || 'none'})")
      nil
    end
  end
end
