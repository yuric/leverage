module Billing
  # Opens Stripe's customer portal for the bound Customer (FR-013 to
  # FR-015): updating the payment method, changing the plan and cancelling
  # at the end of the paid period, as the portal's configuration in Stripe
  # allows. A flow opens the portal straight at one of those pages.
  module Portal
    FLOWS = %w[payment_method_update subscription_update subscription_cancel].freeze

    class UnsafeClassicGrant < StandardError; end

    # The portal writes to Stripe directly, including sessions opened before
    # a grant. It must not be able to credit the unpaid value of a classic
    # grant on a price/quantity change or an immediate cancellation.
    def self.verify_classic_grant!
      service = Billing.client.v1.billing_portal.configurations
      config = if (id = Billing.portal_configuration)
        service.retrieve(id)
      else
        service.list({ is_default: true, limit: 1 }).data.first
      end
      updates = config&.features&.subscription_update
      cancel = config&.features&.subscription_cancel
      if config&.active && updates && cancel
        prorated_update = updates.enabled && Array(updates.default_allowed_updates).intersect?(%w[price quantity]) && updates.proration_behavior != "none"
        prorated_cancel = cancel.enabled && cancel.mode == "immediately" && cancel.proration_behavior != "none"
        return unless prorated_update || prorated_cancel
      end
      raise UnsafeClassicGrant, "To grant this upgrade on Stripe classic billing, turn off portal prorations for price and quantity changes and immediate cancellation. Then review the upgrade again."
    end

    # Open the chosen flow under the same account lock as granting and
    # returning the paid price, so concurrent changes cannot skip the check.
    def self.open(user, flow)
      user.with_lock do
        customer = StripeCustomer.for(user)
        next :no_customer unless customer

        params = { customer: customer.customer_id, return_url: Billing.return_url }
        params[:configuration] = Billing.portal_configuration if Billing.portal_configuration
        subscription = Subscription.for(user)
        if subscription&.ongoing? && subscription.grant_funded_plan
          subscription = Changes.reconcile_expiry(user)
          verify_classic_grant! if subscription&.ongoing? && subscription.grant_funded_plan
        end
        if flow
          next :no_subscription if flow != "payment_method_update" && !subscription&.ongoing?

          params[:flow_data] = { type: flow }
          params[:flow_data][flow.to_sym] = { subscription: subscription.stripe_subscription_id } unless flow == "payment_method_update"
        end
        # A portal session is not a row of the service's own, so each request
        # carries a fresh key; the gem reuses it on its own retries.
        session = Billing.client.v1.billing_portal.sessions.create(params, { idempotency_key: "portal-#{SecureRandom.uuid}" })
        session.url
      end
    rescue UnsafeClassicGrant
      :grant_portal_unavailable
    end
  end
end
