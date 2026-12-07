module Billing
  # Opens Stripe's customer portal for the bound Customer (FR-013 to
  # FR-015): updating the payment method, changing the plan and cancelling
  # at the end of the paid period, as the portal's configuration in Stripe
  # allows. A flow opens the portal straight at one of those pages.
  module Portal
    FLOWS = %w[payment_method_update subscription_update subscription_cancel].freeze

    class UnsafeClassicGrant < StandardError; end
    class UnsafeCustomerEmail < StandardError; end

    # The configuration the portal opens with: the one
    # STRIPE_PORTAL_CONFIGURATION names, else Stripe's default. It is made
    # in Stripe's Dashboard; the service only reads it.
    def self.configuration
      service = Billing.client.v1.billing_portal.configurations
      if (id = Billing.portal_configuration)
        service.retrieve(id)
      else
        service.list({ is_default: true, limit: 1 }).data.first
      end
    end

    # The portal writes to Stripe directly, including sessions opened before
    # a grant. It must not be able to credit the unpaid value of a classic
    # grant on a price/quantity change or an immediate cancellation.
    def self.verify_classic_grant!(config = configuration)
      updates = config&.features&.subscription_update
      cancel = config&.features&.subscription_cancel
      if config&.active && updates && cancel
        prorated_update = updates.enabled && Array(updates.default_allowed_updates).intersect?(%w[price quantity]) && updates.proration_behavior != "none"
        prorated_cancel = cancel.enabled && cancel.mode == "immediately" && cancel.proration_behavior != "none"
        return unless prorated_update || prorated_cancel
      end
      raise UnsafeClassicGrant, "To grant this upgrade on Stripe classic billing, turn off portal prorations for price and quantity changes and immediate cancellation. Then review the upgrade again."
    end

    # The account's email is the Customer's (FR-022). Stripe tells the
    # service of no email change made in the portal, so the portal must not
    # offer one. A configuration that does not say is refused as well.
    def self.verify_customer_email!(config = configuration)
      updates = config&.[](:features)&.[](:customer_update)
      return if updates && (!updates[:enabled] || !Array(updates[:allowed_updates]).include?("email"))

      raise UnsafeCustomerEmail, "The customer portal configuration lets customers change their email. Turn off email updates in the portal's customer information settings in Stripe."
    end

    # Open the chosen flow under the same account lock as granting and
    # returning the paid price, so concurrent changes cannot skip the check.
    # Every session reads the configuration again, since it can change in
    # Stripe at any time.
    def self.open(user, flow)
      user.with_lock do
        customer = StripeCustomer.for(user)
        next :no_customer unless customer

        params = { customer: customer.customer_id, return_url: Billing.return_url }
        params[:configuration] = Billing.portal_configuration if Billing.portal_configuration
        subscription = Subscription.for(user)
        subscription = Changes.reconcile_expiry(user) if subscription&.ongoing? && subscription.grant_funded_plan
        if flow
          next :no_subscription if flow != "payment_method_update" && !subscription&.ongoing?

          params[:flow_data] = { type: flow }
          params[:flow_data][flow.to_sym] = { subscription: subscription.stripe_subscription_id } unless flow == "payment_method_update"
        end
        config = configuration
        verify_customer_email!(config)
        verify_classic_grant!(config) if subscription&.ongoing? && subscription.grant_funded_plan
        # A portal session is not a row of the service's own, so each request
        # carries a fresh key; the gem reuses it on its own retries.
        session = Billing.client.v1.billing_portal.sessions.create(params, { idempotency_key: "portal-#{SecureRandom.uuid}" })
        session.url
      end
    rescue UnsafeClassicGrant
      :grant_portal_unavailable
    rescue UnsafeCustomerEmail => error
      # The operator's to fix in Stripe; the owner is told to try later.
      Rails.logger.error(error.message)
      :portal_unavailable
    end
  end
end
