module Billing
  # Opens and cancels Stripe Checkout for a plan (FR-009 to FR-011, ADR
  # 0023). Each call locks the owner's account row, so choosing twice reopens
  # the one open session for the plan instead of creating another.
  module Checkout
    Opened = Data.define(:url, :plan, :expires_at)

    class << self
      # Returns an Opened, or :subscribed when the owner already has a
      # subscription that has not ended.
      def open(user, plan)
        user.with_lock do
          current = Changes.reconcile_expiry(user)
          next :settling if SubscriptionRevocation.blocks_checkout?(user)
          next :subscribed if current&.ongoing?

          attempt = CheckoutAttempt.open_for(user)
          # A released service could mark a session complete without the
          # subscription snapshot. Recover it before offering new Checkout.
          attempt ||= CheckoutAttempt.current_environment.where(user: user, status: "complete").order(created_at: :desc).first
          if attempt
            session, verified = settle(attempt)
            if session.status == "complete"
              # Stripe may report the completion before the subscription ID.
              # Keep the open attempt as a barrier until a bound snapshot
              # proves that this paid subscription ended.
              snapshot = Subscription.for(user)
              next :subscribed unless verified && snapshot&.ended?
            end
            next opened(attempt, session) if attempt.status == "open" && attempt.plan == plan
            next :subscribed if attempt.status == "open" && expire(attempt) == :complete
          end
          create(user, plan)
        end
      end

      # Cancel while checkout is open: expires the session. A completion that
      # wins the race is kept, and the next read shows it.
      def cancel(user)
        user.with_lock do
          attempt = CheckoutAttempt.open_for(user)
          next unless attempt

          session, = settle(attempt)
          expire(attempt) if attempt.status == "open" && session.status == "open"
        end
      end

      # Expires the owner's open session for account deletion, holding no
      # lock while Stripe answers. The deletion then checks, under its
      # locks, that no session is open and no subscription would be billed.
      # A completion that wins the race is recorded, subscription first.
      def close(user)
        attempt = CheckoutAttempt.open_for(user)
        return unless attempt

        session, = settle(attempt)
        expire(attempt) if attempt.status == "open" && session.status == "open"
      end

      private

      def create(user, plan)
        customer = StripeCustomer.ensure!(user)
        attempt = CheckoutAttempt.create!(user: user, livemode: Billing.livemode?, plan: plan)
        session = Billing.client.v1.checkout.sessions.create(
          {
            mode: "subscription",
            customer: customer.customer_id,
            customer_update: { address: "auto" },
            client_reference_id: user.id,
            line_items: [{ price: Billing.price_for(plan), quantity: 1 }],
            automatic_tax: { enabled: true },
            metadata: { leverage_account_id: user.id, plan: plan },
            subscription_data: { metadata: { leverage_account_id: user.id, plan: plan } },
            success_url: Billing.return_url,
            cancel_url: Billing.return_url
          },
          { idempotency_key: attempt.idempotency_key }
        )
        attempt.update!(stripe_session_id: session.id, expires_at: Time.zone.at(session.expires_at))
        opened(attempt, session)
      end

      def opened(attempt, session)
        Opened.new(url: session.url, plan: attempt.plan, expires_at: attempt.expires_at)
      end

      # Reads the attempt's session from Stripe and records a completion or
      # an expiry the webhook has not delivered yet. A completion records
      # its subscription before the attempt, so a Stripe failure between
      # the two leaves the attempt open even outside a transaction.
      def settle(attempt)
        session = Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id)
        verified = Sync.settle_checkout!(session, binding: StripeCustomer.for(attempt.user), attempt: attempt)
        [session, verified]
      end

      # Returns :complete when the session completed before it could expire.
      def expire(attempt)
        Billing.client.v1.checkout.sessions.expire(attempt.stripe_session_id, {}, { idempotency_key: attempt.idempotency_key("expire") })
        attempt.update!(status: "expired")
        :expired
      rescue Stripe::InvalidRequestError
        settle(attempt)
        raise if attempt.status == "open"

        attempt.status == "complete" ? :complete : :expired
      end
    end
  end
end
