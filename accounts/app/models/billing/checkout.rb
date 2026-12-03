module Billing
  # Opens and cancels Stripe Checkout for a plan (FR-009 to FR-011, ADR
  # 0023). Each call locks the owner's account row, so choosing twice reopens
  # the one open session for the plan instead of creating another.
  module Checkout
    Opened = Data.define(:url, :plan, :expires_at)
    # A Stripe error raised once the account's row lock is released, so the
    # attempt row the call kept or removed stays that way.
    Deferred = Data.define(:error)

    class << self
      # Returns an Opened, or :subscribed when the owner already has a
      # subscription that has not ended.
      def open(user, plan)
        raised(user.with_lock do
          next :subscribed if Subscription.for(user)&.ongoing?

          attempt = CheckoutAttempt.open_for(user)
          if attempt
            asked = ask_again(attempt)
            next asked if asked.is_a?(Deferred)

            session = settle(attempt)
            next :subscribed if attempt.status == "complete"
            next opened(attempt, session) if attempt.status == "open" && attempt.plan == plan
            next :subscribed if attempt.status == "open" && expire(attempt) == :complete
          end
          create(user, plan)
        end)
      end

      # Cancel while checkout is open: expires the session. A completion that
      # wins the race is kept, and the next read shows it.
      def cancel(user)
        raised(user.with_lock do
          attempt = CheckoutAttempt.open_for(user)
          next unless attempt

          shut(attempt)
        end)
      end

      # Expires the owner's open session for account deletion, holding no
      # lock while Stripe answers. The deletion then checks, under its
      # locks, that no session is open and no subscription would be billed.
      # A completion that wins the race is recorded, subscription first.
      def close(user)
        attempt = CheckoutAttempt.open_for(user)
        raised(shut(attempt)) if attempt
      end

      private

      def raised(result)
        raise result.error if result.is_a?(Deferred)

        result
      end

      def create(user, plan)
        StripeCustomer.ensure!(user)
        attempt = CheckoutAttempt.create!(user: user, livemode: Billing.livemode?, plan: plan)
        session = request_session(attempt)
        session.is_a?(Deferred) ? session : opened(attempt, session)
      end

      # Asks Stripe for the attempt's session with the attempt's key. When
      # the answer is lost, Stripe may have created it: the attempt is kept
      # with its key and no session, and the next call asks again with the
      # same key, so Stripe answers the session it created instead of
      # creating another. An error Stripe answered removes the attempt.
      # Either error is raised after the lock is released.
      def request_session(attempt)
        plan = attempt.plan
        session = Billing.client.v1.checkout.sessions.create(
          {
            mode: "subscription",
            customer: StripeCustomer.for(attempt.user).customer_id,
            customer_update: { address: "auto" },
            client_reference_id: attempt.user_id,
            line_items: [{ price: Billing.price_for(plan), quantity: 1 }],
            automatic_tax: { enabled: true },
            metadata: { leverage_account_id: attempt.user_id, plan: plan },
            subscription_data: { metadata: { leverage_account_id: attempt.user_id, plan: plan } },
            success_url: Billing.return_url,
            cancel_url: Billing.return_url
          },
          { idempotency_key: attempt.idempotency_key }
        )
        attempt.update!(stripe_session_id: session.id, expires_at: Time.zone.at(session.expires_at))
        session
      rescue Stripe::APIConnectionError => error
        Deferred.new(error)
      rescue Stripe::StripeError => error
        attempt.destroy!
        Deferred.new(error)
      end

      # An attempt whose session Stripe has not answered yet is asked again.
      def ask_again(attempt)
        request_session(attempt) unless attempt.stripe_session_id
      end

      def shut(attempt)
        asked = ask_again(attempt)
        return asked if asked.is_a?(Deferred)

        settle(attempt)
        expire(attempt) if attempt.status == "open"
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
        case session.status
        when "complete"
          if session.subscription
            Billing::Sync.subscription!(session.subscription.is_a?(String) ? session.subscription : session.subscription.id,
              customer: session.customer)
          end
          attempt.update!(status: "complete")
        when "expired"
          attempt.update!(status: "expired")
        end
        session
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
