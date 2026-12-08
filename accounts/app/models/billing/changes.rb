module Billing
  # Changes the owner's subscription from the app's own sheets (ADR 0023):
  # the plan (FR-014), and cancelling at the end of the paid period
  # (FR-015). An upgrade is charged when it is made and a downgrade is
  # credited on the next payment (ADR 0053). Stripe asks nothing again. Each
  # call locks the owner's account row, settles the snapshot to Stripe's
  # answer before the lock is released, and returns :changed, a NotPaid, or
  # a refusal. A caller may pass a block to recheck a reviewed subscription
  # under that lock. The call returns :unavailable if the review is stale.
  module Changes
    # An upgrade whose charge Stripe could not take: the plan is unchanged,
    # and Stripe holds the change as a pending update until its invoice is
    # paid. invoice_url is that open invoice's Stripe page, where the
    # customer can pay it or confirm it with their bank.
    NotPaid = Data.define(:needs_authentication, :invoice_url)

    class << self
      # Whether the row is of an ongoing subscription whose period or set
      # end has passed, which reconcile_expiry reads from Stripe again.
      def expired?(row)
        return false unless row&.ongoing?

        ending = row.cancel_at || row.current_period_end
        !ending.nil? && ending <= Time.current
      end

      def reconcile_expiry(user)
        row = Subscription.for(user)
        return row unless Billing.configured? && expired?(row)

        user.with_lock do
          row = Subscription.for(user)
          Sync.subscription!(row.stripe_subscription_id) if expired?(row)
          Subscription.for(user)
        end
      end

      def quote(user, action:, actor:, plan: nil)
        user.with_lock do
          terms = ChangeReview.terms(user, action: action, plan: plan, actor: actor, at: Time.current.to_i)
          next unless terms

          reviews = SubscriptionReview.where(user: user, livemode: Billing.livemode?, actor: actor)
          reviews.outstanding.update_all(consumed_at: Time.current)
          review = reviews.create!(terms: terms)
          terms.slice(*ChangeReview::PUBLIC).merge("token" => review.confirmation)
        end
      end

      def confirm(user, token:, actor:, action: nil, plan: nil)
        pending = nil
        outcome = user.with_lock do
          review = SubscriptionReview.for_confirmation(user, token, actor: actor)
          next :unavailable unless review && review.created_at > 15.minutes.ago

          terms = review.terms
          next :unavailable if (action && action != terms["action"]) || (plan && plan != terms["plan"])
          actual = ChangeReview.terms(user, action: terms.fetch("action"), plan: terms.fetch("plan"), actor: actor,
            at: Time.iso8601(terms.fetch("effective_at")).to_i)
          # Stripe may have applied an earlier attempt whose answer was lost,
          # so the review is kept for its event rather than destroyed.
          review.update!(consumed_at: Time.current)
          next :unavailable unless actual == terms && Time.iso8601(terms.fetch("period_ends_at")) > Time.current

          operation = "subscription-review-#{review.id}"
          begin
            result = Billing.client.v1.subscriptions.update(terms.fetch("subscription"), ChangeReview.parameters(terms),
              { idempotency_key: operation })
          rescue Stripe::InvalidRequestError
            # The term can end between the last read and the Stripe write.
            Sync.subscription!(terms.fetch("subscription"))
            next :unavailable if Subscription.for(user)&.ended?
            raise
          end
          kind, id = actor.split(":", 2)
          Sync.apply!(result, actor: kind, actor_id: id, source: operation)
          # The review stays consumed: a later payment applies the change
          # without naming this request.
          if result[:pending_update]
            pending = result
            next :pending
          end

          # Stripe's answer named the actor, under the key its event repeats.
          review.destroy!
          :changed
        end
        outcome == :pending ? not_paid(pending) : outcome
      end

      # Returns :changed, a NotPaid, :no_subscription, :unavailable, or :ending
      # when the subscription is set to end, since a change would leave a
      # proration on its last invoice. This is the route of released builds that
      # predate change review.
      def change_plan(user, plan)
        pending = nil
        outcome = user.with_lock do
          row = Subscription.for(user)
          next :no_subscription unless row&.ongoing?
          next :unavailable if block_given? && !yield(row)
          next :unavailable if SubscriptionRevocation.blocks_checkout?(user)
          next :ending if row.ending?

          remote = Billing.client.v1.subscriptions.retrieve(row.stripe_subscription_id, { expand: Sync::EXPAND })
          Sync.apply!(remote)
          next :ending if remote.cancel_at_period_end || remote.cancel_at
          next :unavailable if ChangeReview.funded_price(remote)
          next :unavailable if !%w[active trialing].include?(remote.status) || remote[:pause_collection] ||
            remote[:schedule] || remote[:pending_update] || row.reload.payment_due? || !remote.items.data.one? ||
            remote.items[:has_more]

          item = remote.items.data.first
          next :unavailable unless (item[:quantity] || 1) == 1
          target_price = Billing.price_for(plan)
          next :unavailable unless target_price
          next :changed if item.price.id == target_price

          source = item.price[:unit_amount] ? item.price : Billing.client.v1.prices.retrieve(item.price.id)
          target = Billing.client.v1.prices.retrieve(target_price)
          next :unavailable unless target.id == target_price && target[:active] != false &&
            ChangeReview.fixed_price?(source) && ChangeReview.fixed_price?(target) &&
            same_schedule?(source, target)

          params = {
            items: [{ id: item.id, price: target_price }],
            proration_behavior: "create_prorations",
            metadata: { plan: plan },
            expand: Sync::EXPAND
          }
          if target.unit_amount > source.unit_amount
            params.merge!(proration_behavior: "always_invoice", payment_behavior: "pending_if_incomplete")
          end
          operation = key(row.reload, "plan-#{plan}")
          result = Billing.client.v1.subscriptions.update(row.stripe_subscription_id, params, { idempotency_key: operation })
          Sync.apply!(result, actor: "customer", actor_id: user.id, source: operation)
          if result[:pending_update]
            row.touch
            pending = result
            next :pending
          end
          :changed
        end
        outcome == :pending ? not_paid(pending) : outcome
      end

      # Returns :changed, :no_subscription, :pending_update, or :unavailable.
      # A subscription already set to end is left as it is.
      def cancel(user)
        user.with_lock do
          row = Subscription.for(user)
          next :no_subscription unless row&.ongoing?
          next :unavailable if block_given? && !yield(row)
          next :unavailable if SubscriptionRevocation.blocks_checkout?(user)
          next :changed if row.ending?

          remote = Billing.client.v1.subscriptions.retrieve(row.stripe_subscription_id, { expand: Sync::EXPAND })
          Sync.apply!(remote)
          next :pending_update if remote[:pending_update]
          next :no_subscription unless row.reload.ongoing?
          next :changed if remote.cancel_at_period_end || remote.cancel_at

          params = { cancel_at_period_end: true, expand: Sync::EXPAND }
          operation = key(row, "cancel")
          Sync.apply!(Billing.client.v1.subscriptions.update(row.stripe_subscription_id, params, { idempotency_key: operation }),
            actor: "customer", actor_id: user.id, source: operation)
          :changed
        end
      end

      private

      def same_schedule?(source, target)
        [source[:currency], source[:recurring]&.[](:interval), source[:recurring]&.[](:interval_count)] ==
          [target[:currency], target[:recurring]&.[](:interval), target[:recurring]&.[](:interval_count)]
      end

      # What the customer is told of a pending upgrade: whether the bank asks
      # them to confirm the payment, and the invoice's page, read again so
      # only this subscription's open upgrade invoice is linked. Runs after
      # the lock and transaction commit so a transient read failure never
      # rolls back the recorded state or hides the 402.
      def not_paid(result)
        id = id_of(result[:latest_invoice])
        invoice = id && Billing.client.v1.invoices.retrieve(id, { expand: ["payments.data.payment.payment_intent"] })
        unless upgrade_invoice?(result, invoice)
          return NotPaid.new(needs_authentication: false, invoice_url: nil)
        end

        intents = Array(invoice[:payments]&.[](:data)).filter_map { |payment| payment[:payment]&.[](:payment_intent) }
        NotPaid.new(needs_authentication: intents.any? { |intent| intent.respond_to?(:status) && intent.status == "requires_action" },
          invoice_url: https_url(invoice[:hosted_invoice_url]))
      rescue Stripe::StripeError => error
        Rails.logger.warn("Upgrade invoice lookup failed (#{error.class.name}, request #{error.request_id || 'none'})")
        NotPaid.new(needs_authentication: false, invoice_url: nil)
      end

      def upgrade_invoice?(result, invoice)
        invoice && invoice.status == "open" &&
          invoice[:billing_reason] == "subscription_update" &&
          id_of(invoice[:customer]) == id_of(result[:customer]) &&
          id_of(invoice[:parent]&.[](:subscription_details)&.[](:subscription)) == result.id
      end

      def https_url(value)
        return unless value.is_a?(String)

        uri = URI.parse(value)
        value if uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil?
      rescue URI::InvalidURIError
        nil
      end

      def id_of(value) = value.is_a?(String) ? value : value&.id

      # Derived from the snapshot row and the moment it last changed, so a
      # retry of the same request repeats its key, and a later change, made
      # after the snapshot took the earlier one, has a key of its own.
      def key(row, action)
        "subscription-#{row.id}-#{action}-#{row.updated_at.utc.strftime('%s%6N')}"
      end
    end
  end
end
