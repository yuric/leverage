module Billing
  # Settles the service's snapshot to Stripe's current objects (ADR 0023). An
  # event is only a signal: each method fetches the object it names, so a
  # retried or out-of-order delivery ends at Stripe's current state.
  module Sync
    EXPAND = %w[default_payment_method customer.invoice_settings.default_payment_method].freeze
    SETTLED_INVOICE = %w[paid void uncollectible].freeze
    READS = 3
    UNCHECKED = Object.new.freeze

    # Stripe's subscription changed under each of the READS reads. The
    # caller answers an error: Stripe delivers the event again, and a
    # Checkout is left open for the next attempt to settle.
    class Stale < StandardError; end

    class << self
      def checkout_session!(session_id)
        session = Billing.client.v1.checkout.sessions.retrieve(session_id)
        attempt = CheckoutAttempt.find_by(stripe_session_id: session.id)
        attempt&.update!(status: session.status == "complete" ? "complete" : "expired") unless session.status == "open"
        subscription!(id_of(session.subscription)) if session.subscription
      end

      # Two deliveries at once may read Stripe in one order and write in the
      # other. A read is written only if no other write of that
      # subscription's snapshot happened since just before it, else it is
      # read again, so an earlier read never replaces a later one. Raises
      # Stale after READS such reads. The first read holds no lock of this
      # method's; a read again inside a caller's transaction (a webhook
      # delivery, a Checkout settled under the account's row lock) still
      # holds the account's row lock its write took.
      def subscription!(subscription_id)
        READS.times do
          seen = version(subscription_id)
          remote = Billing.client.v1.subscriptions.retrieve(subscription_id, { expand: EXPAND })
          return if apply!(remote, unless_written_since: seen) != :stale
        end
        raise Stale, "subscription changed under #{READS} reads"
      end

      # Replaces the snapshot with a subscription Stripe answered with,
      # expanded with EXPAND: one it was asked for, or the result of a change.
      # Returns :stale, writing nothing, when the snapshot of that
      # subscription was written since version `unless_written_since`.
      def apply!(remote, unless_written_since: UNCHECKED)
        binding = binding_for(remote.customer)
        return unless binding

        binding.user.with_lock do
          next :stale unless unless_written_since.equal?(UNCHECKED) || version(remote.id) == unless_written_since

          row = Subscription.find_or_initialize_by(user: binding.user, livemode: binding.livemode)
          next unless replaces?(row, remote)

          row.clear_payment_due if row.stripe_subscription_id != remote.id
          row.assign_attributes(attributes_of(remote))
          row.clear_payment_due if row.ended?
          row.save!
          # Counted even when nothing changed, and without touching
          # updated_at, from which Changes derives its idempotency keys.
          Subscription.where(id: row.id).update_all("sync_version = sync_version + 1")
        end
      end

      # A failed attempt sets the payment due, with its deadline at the first
      # failed attempt plus 14 days. A paid, void or uncollectible invoice
      # clears it. The invoice is read again under the account's row lock
      # and that read decides, so a failure read before a payment that
      # another delivery already recorded never marks the payment due.
      def invoice!(invoice_id, failed_at: nil)
        invoice = Billing.client.v1.invoices.retrieve(invoice_id)
        subscription_id = invoice.parent&.subscription_details&.subscription
        return unless subscription_id && binding_for(invoice.customer)

        subscription!(id_of(subscription_id))
        binding = binding_for(invoice.customer)
        binding.user.with_lock do
          invoice = Billing.client.v1.invoices.retrieve(invoice_id)
          row = Subscription.find_by(user: binding.user, livemode: binding.livemode, stripe_subscription_id: id_of(subscription_id))
          next unless row && !row.ended?

          if SETTLED_INVOICE.include?(invoice.status)
            row.clear_payment_due if row.failed_invoice_id == invoice.id
          elsif failed_at && invoice.status == "open"
            first = [row.failed_invoice_id == invoice.id ? row.first_failed_at : nil, failed_at].compact.min
            row.assign_attributes(failed_invoice_id: invoice.id, failed_amount_cents: invoice.amount_due,
              failed_currency: invoice.currency, first_failed_at: first,
              payment_due_by: first + Billing::PAYMENT_DUE_DAYS.days)
          end
          row.save!
        end
      end

      # A change to the Customer's default payment method refreshes the
      # payment method summary.
      def customer!(customer_id)
        binding = binding_for(customer_id)
        row = binding && Subscription.find_by(user: binding.user, livemode: binding.livemode)
        subscription!(row.stripe_subscription_id) if row
      end

      private

      # How many times the snapshot of this subscription was written, nil
      # without one, read past the query cache. Every write counts, one that
      # changes nothing too: Stripe can go from one state to another and
      # back, so an unchanged snapshot does not mean no write happened.
      def version(subscription_id)
        Subscription.uncached do
          Subscription.where(stripe_subscription_id: subscription_id, livemode: Billing.livemode?).pick(:sync_version)
        end
      end

      def binding_for(customer)
        StripeCustomer.includes(:user).find_by(customer_id: id_of(customer), livemode: Billing.livemode?)
      end

      def id_of(value)
        value.is_a?(String) ? value : value&.id
      end

      # The newest subscription that has not ended wins; an ended one never
      # replaces a different one that is still going.
      def replaces?(row, remote)
        return true if row.new_record? || row.stripe_subscription_id == remote.id
        return true if row.ended?
        return false if ended?(remote)

        Time.zone.at(remote.created) >= row.stripe_created_at
      end

      def ended?(remote)
        !Subscription::ONGOING.include?(remote.status) && remote.status != "incomplete"
      end

      def attributes_of(remote)
        item = remote.items.data.first
        {
          stripe_subscription_id: remote.id,
          stripe_created_at: Time.zone.at(remote.created),
          plan: Billing.plan_for_price(item&.price&.id),
          status: remote.status,
          current_period_end: at(item&.current_period_end),
          cancel_at_period_end: remote.cancel_at_period_end == true,
          cancel_at: at(remote.cancel_at),
          ended_at: at(remote.ended_at)
        }.merge(payment_method_of(remote))
      end

      def at(seconds)
        seconds && Time.zone.at(seconds)
      end

      # Only what FR-016 allows: the kind, and for a card its brand, last
      # four digits and expiry date.
      def payment_method_of(remote)
        method = remote.default_payment_method
        customer = remote.customer
        if !method.respond_to?(:type) && customer.respond_to?(:invoice_settings)
          method = customer.invoice_settings&.default_payment_method
        end
        empty = { payment_method_kind: nil, card_brand: nil, card_last4: nil, card_exp_month: nil, card_exp_year: nil }
        return empty unless method.respond_to?(:type)
        return empty.merge(payment_method_kind: method.type) unless method.type == "card"

        card = method.card
        wallet = card.wallet&.type
        kind = %w[apple_pay link].include?(wallet) ? wallet : "card"
        empty.merge(payment_method_kind: kind, card_brand: card.brand, card_last4: card.last4,
          card_exp_month: card.exp_month, card_exp_year: card.exp_year)
      end
    end
  end
end
