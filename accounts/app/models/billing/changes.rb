module Billing
  # Changes the owner's subscription from the app's own sheets (ADR 0023):
  # the plan, with Stripe's default proration (FR-014), and cancelling at
  # the end of the paid period (FR-015). Stripe asks nothing again. Each
  # call locks the owner's account row, settles the snapshot to Stripe's
  # answer before the lock is released, and returns :changed, or a refusal.
  # A caller may pass a block to recheck a reviewed subscription under that
  # lock. The call returns :unavailable if the review is stale.
  module Changes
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
        user.with_lock do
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
          # Stripe's answer named the actor, under the key its event repeats.
          review.destroy!
          :changed
        end
      end

      # Returns :changed, :no_subscription, or :ending when the subscription
      # is set to end, since a change would leave a proration on its last
      # invoice.
      def change_plan(user, plan)
        user.with_lock do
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
            remote[:schedule] || remote[:pending_update] || row.reload.payment_due? || !remote.items.data.one?

          item = remote.items.data.first
          next :changed if item.price.id == Billing.price_for(plan)

          params = {
            items: [{ id: item.id, price: Billing.price_for(plan) }],
            proration_behavior: "create_prorations",
            metadata: { plan: plan },
            expand: Sync::EXPAND
          }
          operation = key(row.reload, "plan-#{plan}")
          Sync.apply!(Billing.client.v1.subscriptions.update(row.stripe_subscription_id, params, { idempotency_key: operation }),
            actor: "customer", actor_id: user.id, source: operation)
          :changed
        end
      end

      # Returns :changed or :no_subscription. A subscription already set to
      # end is left as it is.
      def cancel(user)
        user.with_lock do
          row = Subscription.for(user)
          next :no_subscription unless row&.ongoing?
          next :unavailable if block_given? && !yield(row)
          next :unavailable if SubscriptionRevocation.blocks_checkout?(user)
          next :changed if row.ending?

          params = { cancel_at_period_end: true, expand: Sync::EXPAND }
          operation = key(row, "cancel")
          Sync.apply!(Billing.client.v1.subscriptions.update(row.stripe_subscription_id, params, { idempotency_key: operation }),
            actor: "customer", actor_id: user.id, source: operation)
          :changed
        end
      end

      private

      # Derived from the snapshot row and the moment it last changed, so a
      # retry of the same request repeats its key, and a later change, made
      # after the snapshot took the earlier one, has a key of its own.
      def key(row, action)
        "subscription-#{row.id}-#{action}-#{row.updated_at.utc.strftime('%s%6N')}"
      end
    end
  end
end
