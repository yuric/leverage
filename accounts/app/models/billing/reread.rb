module Billing
  # Reads Stripe again, from the subscription read, for an owner whose
  # stored state may lag a webhook Stripe has not delivered yet: an open
  # Checkout attempt or request, whose session may have been paid; a
  # completed attempt that names no subscription; or a payment due, whose
  # invoice may have been paid since. Without it such an owner reads as
  # having no subscription, or a declined card, until Stripe delivers the
  # event again, which can take a day. Redelivery stays the backstop.
  #
  # It writes only through Sync, the webhook's own path: each Checkout
  # session the owner has open or unrecorded, then each of the Customer's
  # subscriptions that has not ended (and the recorded one, ended or not),
  # then the failed invoice once it reads settled. No lock is held while
  # Stripe answers; Sync takes the account's row lock for each write, as
  # account deletion's close does (ADR 0040).
  #
  # At most once per Customer every INTERVAL, across processes: the read
  # claims stripe_customers.stripe_reread_at with one UPDATE before it asks
  # Stripe, so a failed or slow read also waits its turn. A Stripe failure
  # is logged and changes nothing more; the read answers what is stored.
  module Reread
    INTERVAL = 30.seconds

    class << self
      def settle(user)
        return unless Billing.configured?

        binding = StripeCustomer.for(user)
        return unless binding && due?(user) && claim(binding)

        settled = settle_checkouts(user, binding)
        settle_subscriptions(user, binding, settled)
        row = Subscription.for(user)
        Sync.invoice!(row.failed_invoice_id, settled_only: true) if row&.payment_due? && row.failed_invoice_id && !row.ended?
      rescue Stripe::StripeError, Sync::Stale => error
        request_id = error.respond_to?(:request_id) ? error.request_id : nil
        Rails.logger.warn("Subscription reread failed (#{error.class.name}, request #{request_id || 'none'})")
      end

      private

      def due?(user)
        checkouts(user).exists? || CheckoutRequest.pending_for(user).present? || Subscription.for(user)&.payment_due?
      end

      # The owner's open attempt and completed attempts that name no
      # subscription (Checkout.unrecorded_completions), in the service's
      # Stripe environment.
      def checkouts(user)
        CheckoutAttempt.current_environment.where(user: user)
          .merge(CheckoutAttempt.where(status: "open").or(CheckoutAttempt.where(status: "complete", stripe_subscription_id: nil)))
      end

      def claim(binding)
        now = Time.current
        StripeCustomer.where(id: binding.id).where("stripe_reread_at IS NULL OR stripe_reread_at <= ?", now - INTERVAL)
          .update_all(stripe_reread_at: now) == 1
      end

      # Returns the ids of the subscriptions the sessions recorded. A
      # session Stripe does not hold under this key (resource_missing) is
      # left to account deletion's close, and the others are still read.
      def settle_checkouts(user, binding)
        checkouts(user).order(created_at: :asc, id: :asc).to_a.filter_map do |attempt|
          session = Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id)
          Sync.settle_checkout!(session, binding: binding, attempt: attempt)&.id
        rescue Stripe::InvalidRequestError => error
          raise unless error.http_status == 404 && error.code == "resource_missing"
        end
      end

      def settle_subscriptions(user, binding, settled)
        recorded = Subscription.for(user)&.stripe_subscription_id
        Billing.client.v1.subscriptions.list({ customer: binding.customer_id, status: "all", limit: 100 }).auto_paging_each do |remote|
          next if settled.include?(remote.id)
          next if Checkout::ENDED.include?(remote.status) && remote.id != recorded

          Sync.subscription!(remote.id, binding: binding)
        end
      end
    end
  end
end
