module Billing
  # Changes the owner's subscription from the app's own sheets (ADR 0023):
  # the plan, with Stripe's default proration (FR-014), and cancelling at
  # the end of the paid period (FR-015). Stripe asks nothing again. Each
  # call locks the owner's account row, settles the snapshot to Stripe's
  # answer before the lock is released, and returns :changed, or a refusal.
  module Changes
    class << self
      # Returns :changed, :no_subscription, or :ending when the subscription
      # is set to end, since a change would leave a proration on its last
      # invoice.
      def change_plan(user, plan)
        user.with_lock do
          row = Subscription.for(user)
          next :no_subscription unless row&.ongoing?
          next :ending if ending?(row)

          remote = Billing.client.v1.subscriptions.retrieve(row.stripe_subscription_id, { expand: Sync::EXPAND })
          Sync.apply!(remote)
          next :ending if remote.cancel_at_period_end || remote.cancel_at

          item = remote.items.data.first
          next :changed if item.price.id == Billing.price_for(plan)

          params = {
            items: [{ id: item.id, price: Billing.price_for(plan) }],
            proration_behavior: "create_prorations",
            metadata: { plan: plan },
            expand: Sync::EXPAND
          }
          Sync.apply!(Billing.client.v1.subscriptions.update(row.stripe_subscription_id, params,
            { idempotency_key: key(row.reload, "plan-#{plan}") }))
          :changed
        end
      end

      # Returns :changed or :no_subscription. A subscription already set to
      # end is left as it is.
      def cancel(user)
        user.with_lock do
          row = Subscription.for(user)
          next :no_subscription unless row&.ongoing?
          next :changed if ending?(row)

          params = { cancel_at_period_end: true, expand: Sync::EXPAND }
          Sync.apply!(Billing.client.v1.subscriptions.update(row.stripe_subscription_id, params,
            { idempotency_key: key(row, "cancel") }))
          :changed
        end
      end

      private

      def ending?(row)
        row.cancel_at_period_end || row.cancel_at.present?
      end

      # Derived from the snapshot row and the moment it last changed, so a
      # retry of the same request repeats its key, and a later change, made
      # after the snapshot took the earlier one, has a key of its own.
      def key(row, action)
        "subscription-#{row.id}-#{action}-#{row.updated_at.utc.strftime('%s%6N')}"
      end
    end
  end
end
