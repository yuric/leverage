module Billing
  # Opens Stripe's customer portal for the bound Customer (FR-013 to
  # FR-015): updating the payment method, changing the plan and cancelling
  # at the end of the paid period, as the portal's configuration in Stripe
  # allows. A flow opens the portal straight at one of those pages.
  module Portal
    FLOWS = %w[payment_method_update subscription_update subscription_cancel].freeze
    SUBSCRIPTION_FLOWS = %w[subscription_update subscription_cancel].freeze

    class UnsafeClassicGrant < StandardError; end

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

    EMAIL_UPDATES_WARNING = "The customer portal configuration lets customers change their email, or does not say. " \
      "Leverage sets the account's email back on the next customer.updated event; turn off email updates " \
      "in the portal's customer information settings in Stripe to avoid the drift.".freeze

    # The account's email is the Customer's (FR-022), and Stripe tells the
    # service of no email change made in the portal. A configuration that
    # allows one, or does not say, is warned of once per process and still
    # opens: a portal that would not open would also stop the owner
    # updating the payment method after a failed renewal. The drift is
    # corrected on the Customer's next customer.updated event
    # (Sync.customer_email!).
    def self.warn_of_customer_email(config, logger: Rails.logger)
      updates = config&.[](:features)&.[](:customer_update)
      return if updates && (!updates[:enabled] || !Array(updates[:allowed_updates]).include?("email"))

      first = @warning_mutex.synchronize { !@email_warned && (@email_warned = true) }
      logger.warn(EMAIL_UPDATES_WARNING) if first
    end

    # For tests: warn again on the next portal session.
    def self.forget_email_warning
      @warning_mutex.synchronize { @email_warned = false }
    end

    # Open the chosen flow under the same account lock as granting and
    # returning the paid price, so concurrent changes cannot skip the check.
    # Every session reads the configuration again, since it can change in
    # Stripe at any time. Returns the session's URL, or :no_customer,
    # :no_subscription, :grant_portal_unavailable or, when Stripe refuses
    # the flow (flow_refusal?), :flow_unavailable. Any other Stripe error
    # is raised.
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
        warn_of_customer_email(config)
        verify_classic_grant!(config) if subscription&.ongoing? && subscription.grant_funded_plan
        # A portal session is not a row of the service's own, so each request
        # carries a fresh key; the gem reuses it on its own retries.
        begin
          session = Billing.client.v1.billing_portal.sessions.create(params, { idempotency_key: "portal-#{SecureRandom.uuid}" })
        rescue Stripe::InvalidRequestError => error
          raise unless flow_refusal?(flow, error)

          Rails.logger.warn("Stripe refused a portal flow (#{error.class.name}, request #{error.request_id || 'none'})")
          next :flow_unavailable
        end
        session.url
      end
    rescue UnsafeClassicGrant
      :grant_portal_unavailable
    end

    # Whether Stripe, reached, refused the session because of its flow.
    # stripe-ruby raises InvalidRequestError for every 400 and 404, so only
    # this counts: a subscription flow, a 400 that is not a missing object,
    # and no parameter named or one under flow_data. Stripe's public
    # reference does not give the error a session gets for a flow its
    # configuration has off, so this matches by where the error points and
    # not by its message. Only the session's own call is judged: an error
    # of the configuration read or of the expiry read is never a refusal.
    def self.flow_refusal?(flow, error)
      SUBSCRIPTION_FLOWS.include?(flow) && error.http_status == 400 &&
        error.code != "resource_missing" && (error.param.nil? || error.param.start_with?("flow_data"))
    end

    @warning_mutex = Mutex.new
    @email_warned = false
  end
end
