module Billing
  # Confirmed transitions from a bound subscription or invoice. A remote
  # object establishes dates, while only a matching operation names an actor.
  module History
    class << self
      def milestones!(user, remote, event: nil, signup: nil, actor: "unknown", actor_id: nil)
        facts = { user: user, subscription_id: remote.id }
        BillingActivity.record!(**facts, kind: "started", source: "start", occurred_at: at(remote[:start_date] || remote.created),
          actor: signup ? "customer" : "unknown", actor_id: signup && user.id, plan: signup&.plan,
          event_id: (event&.id if signup || event&.type == "customer.subscription.created"))
        if remote[:canceled_at] && (remote.cancel_at_period_end || remote.cancel_at || remote[:canceled_at] != remote.ended_at)
          BillingActivity.cancellation!(**facts, occurred_at: at(remote[:canceled_at]))
        end
        if remote.ended_at
          BillingActivity.record!(**facts, kind: "ended", source: "end", occurred_at: at(remote.ended_at),
            actor: actor, actor_id: actor_id, event_id: (event&.id if event&.type == "customer.subscription.deleted"))
        end
      end

      # The fetched object is today's snapshot. The verified event is
      # evidence of an earlier transition, even if newer changes arrived
      # first. The Stripe request key joins the webhook to a local operation.
      def subscription_event!(user, event, remote)
        if event&.type == "customer.updated"
          settings = event.data[:previous_attributes]&.[](:invoice_settings)
          if settings&.to_hash&.key?(:default_payment_method) && event.data.object.id == object_id_of(remote.customer) &&
              event.created >= remote.created && (!remote.ended_at || event.created <= remote.ended_at) &&
              !remote.default_payment_method && settings[:default_payment_method] != event.data.object[:invoice_settings]&.[](:default_payment_method)
            BillingActivity.record!(user: user, subscription_id: remote.id, source: event.id, event_id: event.id,
              occurred_at: at(event.created), kind: "payment_method_updated")
            return true
          end
        end
        return false unless event&.type == "customer.subscription.updated" && event.data[:previous_attributes]
        object = event.data.object
        return false unless object.id == remote.id && object_id_of(object[:customer]) == object_id_of(remote.customer)
        before = event.data.previous_attributes
        changed = before.to_hash
        source = event[:request]&.[](:idempotency_key).presence || event.id
        facts = { user: user, subscription_id: remote.id, source: source, event_id: event.id, occurred_at: at(event.created) }
        actor = reviewed_actor(user, event, object, source)
        if before[:items]
          old_price = only_price(before.items)
          new_price = only_price(object[:items])
          if old_price && new_price && old_price != new_price
            BillingActivity.record!(**facts, **actor, kind: "plan_changed", previous_plan: Billing.plan_for_price(old_price),
              plan: Billing.plan_for_price(new_price))
          end
        end
        if changed.key?(:cancel_at_period_end) || changed.key?(:cancel_at)
          was_ending = changed.fetch(:cancel_at_period_end, object[:cancel_at_period_end]) ||
            changed.fetch(:cancel_at, object[:cancel_at])
          is_ending = object[:cancel_at_period_end] || object[:cancel_at]
          if !was_ending && is_ending
            BillingActivity.cancellation!(**facts, **actor, occurred_at: at(object[:canceled_at] || event.created))
          elsif was_ending && !is_ending && Subscription::ONGOING.include?(object.status)
            BillingActivity.record!(**facts, **actor, kind: "resumed")
          end
        end
        if changed.key?(:default_payment_method) &&
            object_id_of(before[:default_payment_method]) != object_id_of(object[:default_payment_method])
          BillingActivity.record!(**facts, kind: "payment_method_updated")
        end
        true
      end

      def transitions!(row, previous, source:, actor:, actor_id:, event: nil)
        return unless source && previous
        facts = { user: row.user, subscription_id: row.stripe_subscription_id, source: source, actor: actor,
          actor_id: actor_id, occurred_at: Time.current, event_id: event&.id }
        if previous.plan != row.plan
          BillingActivity.record!(**facts, kind: "plan_changed", previous_plan: previous.plan, plan: row.plan)
        end
        if !previous.ending? && row.ending? && !row.ended?
          BillingActivity.cancellation!(**facts, occurred_at: row.cancellation_requested_at || facts.fetch(:occurred_at))
        elsif previous.ending? && !row.ending? && row.ongoing?
          BillingActivity.record!(**facts, kind: "resumed")
        end
        if previous.values_at(*METHOD_FIELDS) != row.values_at(*METHOD_FIELDS)
          BillingActivity.record!(**facts, kind: "payment_method_updated")
        end
      end

      def invoice!(user, invoice, event: nil, failed_at: nil)
        sub = invoice[:parent]&.[](:subscription_details)&.[](:subscription)
        return unless sub.is_a?(String)
        facts = { user: user, subscription_id: sub, actor: "stripe", event_id: event&.id, currency: invoice.currency }
        if failed_at
          BillingActivity.record!(**facts, kind: "payment_failed", source: event&.id || "failure:#{invoice.id}:#{failed_at.to_i}",
            occurred_at: failed_at, amount_cents: event&.data&.object&.[](:amount_due))
        end
        if invoice.status == "paid"
          paid_at = at(invoice[:status_transitions]&.[](:paid_at))
          paid_at ||= at(event.created) if event&.type == "invoice.paid"
          BillingActivity.record!(**facts, kind: "paid", source: "paid:#{invoice.id}",
            occurred_at: paid_at, amount_cents: invoice[:amount_paid])
        end
      end

      private

      METHOD_FIELDS = %w[payment_method_kind card_brand card_last4 card_exp_month card_exp_year].freeze

      # A timed-out response rolls back the local transaction, leaving the
      # review available. A confirmation sent again, or a newer review,
      # then marks it consumed but keeps it (SubscriptionReview), so the
      # verified Stripe request can still establish who performed its
      # change, in whichever order it arrives, without consuming any other
      # review.
      def reviewed_actor(user, event, object, source)
        prefix = "subscription-review-"
        return {} unless source.start_with?(prefix)
        id = source.delete_prefix(prefix)
        return {} unless Billing::ACCOUNT_ID.match?(id)
        review = SubscriptionReview.find_by(id: id, user: user, livemode: Billing.livemode?)
        return {} unless review && event.created.between?(review.created_at.to_i, (review.created_at + 15.minutes).to_i)
        terms = review.terms
        return {} unless terms["subscription"] == object.id && terms["customer"] == object_id_of(object.customer) &&
          terms["target_price"] == only_price(object[:items])
        actor, actor_id = review.actor.split(":", 2)
        { actor: actor, actor_id: actor_id }
      end

      def object_id_of(value) = value.is_a?(String) ? value : value&.id

      def only_price(items)
        lines = items&.[](:data)
        return unless lines&.one? && !items[:has_more]
        object_id_of(lines.first[:price])
      end

      def at(seconds) = seconds && Time.zone.at(seconds)
    end
  end
end
