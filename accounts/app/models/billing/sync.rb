module Billing
  # Settles the service's snapshot to Stripe's current objects (ADR 0023). An
  # event is only a signal: each method fetches the object it names, so a
  # retried or out-of-order delivery ends at Stripe's current state.
  #
  # Locks are taken in one order: the owner's account row, then a Checkout
  # attempt, as Checkout takes them. The states and their writers are in
  # the service guide (accounts/README.md, "Checkout and subscription
  # state").
  module Sync
    EXPAND = %w[default_payment_method customer.invoice_settings.default_payment_method].freeze
    SETTLED_INVOICE = %w[paid void uncollectible].freeze
    # Stripe's statuses of a subscription that follows the Customer's
    # default payment method.
    FOLLOWS_DEFAULT = %w[active trialing past_due].freeze
    READS = 3
    UNCHECKED = Object.new.freeze

    # The owner's subscription snapshot was written under each of the READS
    # reads. Only a caller outside a transaction can meet this: inside one,
    # the first write's row lock stays held, so the second read settles.
    class Stale < StandardError; end

    class << self
      def checkout_session!(session_id, event: nil)
        session = Billing.client.v1.checkout.sessions.retrieve(session_id)
        binding = binding_for(session.customer)
        return unless binding
        attempt = CheckoutAttempt.find_by(stripe_session_id: session.id, user: binding.user, livemode: binding.livemode)
        settle_checkout!(session, binding: binding, attempt: attempt, event: event)
      end

      def settle_checkout!(session, binding:, attempt:, event: nil)
        return unless binding && id_of(session.customer) == binding.customer_id
        return if attempt && (attempt.stripe_session_id != session.id || attempt.user_id != binding.user_id ||
          attempt.livemode != binding.livemode)

        if session.status == "complete" && session.subscription
          remote = subscription!(id_of(session.subscription), event: event, signup: attempt, binding: binding)
          binding.user.with_lock { attempt.update!(status: "complete", stripe_subscription_id: remote.id) } if remote && attempt
          remote
        elsif session.status == "expired" && attempt
          binding.user.with_lock { attempt.update!(status: "expired") }
          nil
        end
      end

      # Two deliveries at once may read Stripe in one order and write in the
      # other. A read is written only if the owner's snapshot was not
      # written since just before it, else it is read again, so an earlier
      # read never replaces a later one. `customer` names the owner before
      # the read; without it a first read finds the owner. Raises Stale
      # after READS such reads.
      #
      # Locks while Stripe answers: this takes none for a read. A read
      # holds the account's row lock only when the caller's open
      # transaction already holds it, and the write's lock (apply!) is
      # released with the write unless the caller has a transaction open,
      # so only then does a read again hold it. The callers are not all
      # listed here; these show the rule. A webhook delivery runs in one
      # transaction: its first read holds none, except that
      # customer.updated holds the lock when customer_email! took it to
      # set the Customer's email back (with the emails equal it takes
      # none), and a read again holds the lock its write took. Checkout's
      # open and cancel, and Changes (reconcile_expiry, also from
      # Portal.open, and confirm), call under the account's row lock, so
      # every read holds it. Reread, the subscription read's refresh, the
      # admin Plans page and account deletion's Checkout close call with
      # no transaction, so no read holds one.
      def subscription!(subscription_id, customer: nil, binding: nil, event: nil, signup: nil, client: Billing.client)
        if !binding && !customer
          known = Subscription.current_environment.find_by(stripe_subscription_id: subscription_id)
          binding = StripeCustomer.for(known.user) if known
          customer = retrieve(subscription_id, client).customer unless binding
        end
        binding ||= binding_for(customer)
        return unless binding

        READS.times do
          seen = written(binding)
          remote = retrieve(subscription_id, client)
          return unless remote.id == subscription_id && id_of(remote.customer) == binding.customer_id

          applied = apply!(remote, binding: binding, unless_written_since: seen, event: event, signup: signup)
          return remote unless applied == :stale
        end
        raise Stale, "subscription snapshot written under #{READS} reads"
      end

      # Replaces the snapshot with a subscription Stripe answered with,
      # expanded with EXPAND: one it was asked for, or the result of a change.
      # Returns :stale, writing nothing, when the owner's snapshot was
      # written since `unless_written_since`.
      def apply!(remote, actor: "unknown", actor_id: nil, source: nil, event: nil, signup: nil, binding: nil,
                 unless_written_since: UNCHECKED)
        binding ||= binding_for(remote.customer)
        return unless binding && id_of(remote.customer) == binding.customer_id

        binding.user.with_lock do
          next :stale unless unless_written_since.equal?(UNCHECKED) || written(binding) == unless_written_since

          RestoredSubscriptionPrice.remember!(binding, remote)
          row = Subscription.find_or_initialize_by(user: binding.user, livemode: binding.livemode)
          History.milestones!(binding.user, remote, event: event, signup: signup, actor: actor, actor_id: actor_id)
          historical = History.subscription_event!(binding.user, event, remote)
          next unless replaces?(row, remote, signup: signup)

          previous = row.dup if row.stripe_subscription_id == remote.id

          row.clear_payment_due if row.stripe_subscription_id != remote.id
          row.assign_attributes(attributes_of(remote))
          row.clear_payment_due if row.ended?
          row.save!
          SubscriptionRevocation.wake_for_ending(binding.user) unless row.ongoing?
          # Count unchanged reads without touching Changes' idempotency timestamp.
          Subscription.where(id: row.id).update_all("sync_version = sync_version + 1")
          History.transitions!(row, previous, source: source || event&.id, actor: actor, actor_id: actor_id, event: event) unless historical
        end
      end

      # Whether Stripe would still charge a subscription it answered with, by
      # the rule a recorded one is judged by (Subscription#still_billed?).
      # A failed payment shows in the status: past_due or unpaid. A pending
      # update (ADR 0053) holds an open invoice that can still be paid and
      # restart renewal, so it counts as billed until paid or expired.
      def still_billed?(remote)
        return true if remote[:pending_update].present?

        item = remote[:items]&.data&.first
        Subscription.new(status: remote.status, cancel_at_period_end: remote[:cancel_at_period_end] == true,
          cancel_at: at(remote[:cancel_at]), current_period_end: at(item&.[](:current_period_end))).still_billed?
      end

      # A failed attempt sets the payment due, with its deadline at the first
      # failed attempt plus 14 days. A paid, void or uncollectible invoice
      # clears it. The invoice is read again under the account's row lock
      # and that read decides, so a failure read before a payment that
      # another delivery already recorded never marks the payment due.
      #
      # With settled_only (Reread), only an invoice that reads paid, void
      # or uncollectible is recorded. Those states are final in Stripe, so
      # the first read decides as well as one under the lock would, and no
      # lock is held while Stripe answers.
      #
      # An upgrade's own invoice that fails leaves no payment due (ADR
      # 0053): while Stripe holds the upgrade as a pending update, the
      # current plan is paid for, and Stripe voids that invoice when the
      # update lapses.
      def invoice!(invoice_id, failed_at: nil, event: nil, settled_only: false)
        invoice = Billing.client.v1.invoices.retrieve(invoice_id)
        subscription_id = id_of(invoice.parent&.subscription_details&.subscription)
        binding = binding_for(invoice.customer)
        return unless subscription_id && binding
        return if settled_only && !SETTLED_INVOICE.include?(invoice.status)

        remote = subscription!(subscription_id, binding: binding)
        return unless remote
        binding.user.with_lock do
          invoice = Billing.client.v1.invoices.retrieve(invoice_id) unless settled_only
          next unless id_of(invoice.customer) == binding.customer_id &&
            id_of(invoice.parent&.subscription_details&.subscription) == subscription_id

          History.invoice!(binding.user, invoice, event: event, failed_at: failed_at)
          row = Subscription.find_by(user: binding.user, livemode: binding.livemode, stripe_subscription_id: subscription_id)
          next unless row && !row.ended?

          if SETTLED_INVOICE.include?(invoice.status)
            row.clear_payment_due if row.failed_invoice_id == invoice.id
          elsif failed_at && invoice.status == "open" && !pending_upgrade?(remote, invoice)
            first = [row.failed_invoice_id == invoice.id ? row.first_failed_at : nil, failed_at].compact.min
            row.assign_attributes(failed_invoice_id: invoice.id, failed_amount_cents: invoice.amount_due,
              failed_currency: invoice.currency, first_failed_at: first,
              payment_due_by: first + Billing::PAYMENT_DUE_DAYS.days)
          end
          row.save!
        end
      end

      # A change to the Customer's default payment method refreshes the
      # payment method summary and moves the subscription onto it.
      def customer!(customer_id, event: nil)
        binding = binding_for(customer_id)
        row = binding && Subscription.find_by(user: binding.user, livemode: binding.livemode)
        return unless row

        remote = subscription!(row.stripe_subscription_id, event: event, binding: binding)
        follow_customer_default!(remote, binding: binding, event: event) if remote && default_card_changed?(event)
      end

      # The portal's payment method flow sets only the Customer's default,
      # and Stripe charges a subscription's own default first, which
      # Checkout set (finding 3 of the sandbox rehearsal). So when an event
      # says the Customer's default changed and it is not the
      # subscription's, an active, trialing or past_due subscription is
      # moved onto it. While a payment is due and the subscription is on
      # the Customer's default, the open invoice is paid with it (FR-019).
      # Both keys carry the event id: a later switch back to an earlier
      # card is a new request, and a delivery again after a failure asks
      # again under the same key. A decline is left to Stripe's
      # invoice.payment_failed, which keeps the payment due.
      def follow_customer_default!(remote, binding:, event:)
        row = Subscription.find_by(user: binding.user, livemode: binding.livemode, stripe_subscription_id: remote.id)
        return unless row && FOLLOWS_DEFAULT.include?(remote.status)

        customer = remote.customer
        method_id = id_of(customer.invoice_settings&.default_payment_method) if customer.respond_to?(:invoice_settings)
        return unless method_id

        if method_id != id_of(remote.default_payment_method)
          operation = "recover-payment-method-#{remote.id}-#{method_id}-#{event.id}"
          remote = Billing.client.v1.subscriptions.update(remote.id, { default_payment_method: method_id, expand: EXPAND },
            { idempotency_key: operation })
          apply!(remote, binding: binding, actor: "customer", actor_id: binding.user_id, source: operation)
        end
        pay_open_invoice!(remote, row: row.reload, binding: binding, method_id: method_id, event: event)
      end

      # The account's email is the Customer's (FR-022). Stripe tells the
      # service of no change made in Stripe, by the portal or the
      # Dashboard, so a bound Customer whose email differs from the
      # account's gets the account's back. The event's own email is enough,
      # unlike the snapshot: every change sends one carrying its new value,
      # and this only ever writes the account's, so a late event costs a
      # repeated write and nothing else. A Stripe failure rolls the event
      # back for Stripe to deliver again; the key is the event's and the
      # address's, so that delivery is one update.
      def customer_email!(event)
        object = event.data.object
        return unless object.to_hash.key?(:email)

        binding = binding_for(object.id)
        return unless binding
        return if object[:email] == binding.user.email_address

        user = binding.user
        user.with_lock do
          next if object[:email] == user.email_address

          key = "email-restore-#{event.id}-#{Digest::SHA256.hexdigest(user.email_address)}"
          Billing.client.v1.customers.update(binding.customer_id, { email: user.email_address }, { idempotency_key: key })
        end
      end

      private

      def pending_upgrade?(remote, invoice)
        remote[:pending_update].present? && invoice[:billing_reason] == "subscription_update" &&
          id_of(remote[:latest_invoice]) == invoice.id
      end

      def default_card_changed?(event)
        settings = event&.data&.[](:previous_attributes)&.[](:invoice_settings)
        event&.type == "customer.updated" && settings.respond_to?(:to_hash) && settings.to_hash.key?(:default_payment_method)
      end

      def pay_open_invoice!(remote, row:, binding:, method_id:, event:)
        return unless row.payment_due? || remote.status == "past_due"
        return unless id_of(remote.default_payment_method) == method_id

        invoice_id = row.failed_invoice_id || id_of(remote[:latest_invoice])
        return unless invoice_id

        invoice = Billing.client.v1.invoices.retrieve(invoice_id)
        return unless invoice.status == "open" && id_of(invoice.customer) == binding.customer_id &&
          id_of(invoice.parent&.subscription_details&.subscription) == remote.id

        Billing.client.v1.invoices.pay(invoice.id, { payment_method: method_id },
          { idempotency_key: "recover-invoice-#{invoice.id}-#{method_id}-#{event.id}" })
      rescue Stripe::CardError
        nil
      end

      def retrieve(subscription_id, client)
        client.v1.subscriptions.retrieve(subscription_id, { expand: EXPAND })
      end

      # Marks the owner's snapshot, whichever subscription it holds, nil
      # without one, read past the query cache. sync_version counts this
      # code's writes, one that changes nothing included, since Stripe can
      # go from one state to another and back. updated_at adds the writes
      # that do not count, such as an invoice's. It is no guard against a
      # task of the release before sync_version: that code saves a read it
      # made earlier without looking, so a deploy from it turns billing off
      # first (infra/accounts/README.md).
      def written(binding)
        Subscription.uncached do
          Subscription.where(user_id: binding.user_id, livemode: binding.livemode).pick(:sync_version, :updated_at)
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
      def replaces?(row, remote, signup:)
        return true if row.new_record?
        if row.stripe_subscription_id == remote.id
          return !row.ended? || ended?(remote)
        end
        return true if row.ended? && Subscription::ONGOING.include?(remote.status)
        return false if !row.ended? && ended?(remote)
        created = at(remote.created)
        created > row.stripe_created_at || (created == row.stripe_created_at && signup && row.ended? && !ended?(remote))
      end

      def ended?(remote)
        !Subscription::ONGOING.include?(remote.status) && remote.status != "incomplete"
      end

      def attributes_of(remote)
        item = remote.items.data.first
        price = item&.price
        funded = ChangeReview.funded_price(remote) unless ended?(remote)
        {
          started_at: at(remote[:start_date] || remote.created),
          current_period_start: at(item&.[](:current_period_start)),
          cancellation_requested_at: at(remote[:canceled_at]),
          collection_paused: remote[:pause_collection].present?,
          grant_funded_plan: Billing.plan_for_price(funded),
          grant_ends_at: (at(remote.metadata[:leverage_grant_until].to_i) if funded),
          amount_cents: price&.[](:unit_amount), currency: price&.[](:currency),
          interval: price&.[](:recurring)&.[](:interval), interval_count: price&.[](:recurring)&.[](:interval_count),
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
