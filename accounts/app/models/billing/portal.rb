module Billing
  # Opens Stripe's customer portal for the bound Customer (FR-013 to
  # FR-015): updating the payment method, changing the plan and cancelling
  # at the end of the paid period, as the portal's configuration in Stripe
  # allows. A flow opens the portal straight at one of those pages.
  module Portal
    FLOWS = %w[payment_method_update subscription_update subscription_cancel].freeze

    # Returns the portal URL, :no_customer, or :no_subscription when the flow
    # needs a subscription that has not ended.
    def self.open(user, flow)
      customer = StripeCustomer.for(user)
      return :no_customer unless customer

      params = { customer: customer.customer_id, return_url: Billing.return_url }
      params[:configuration] = Billing.portal_configuration if Billing.portal_configuration
      if flow
        subscription = Subscription.for(user)
        return :no_subscription if flow != "payment_method_update" && !subscription&.ongoing?

        params[:flow_data] = { type: flow }
        params[:flow_data][flow.to_sym] = { subscription: subscription.stripe_subscription_id } unless flow == "payment_method_update"
      end
      # A portal session is not a row of the service's own, so each request
      # carries a fresh key; the gem reuses it on its own retries.
      session = Billing.client.v1.billing_portal.sessions.create(params, { idempotency_key: "portal-#{SecureRandom.uuid}" })
      session.url
    end
  end
end
