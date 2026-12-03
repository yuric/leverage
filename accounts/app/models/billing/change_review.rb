module Billing
  # Builds the same set of terms for display and for the last check before a
  # write. Pinning Stripe's proration_date makes the two amounts comparable.
  module ChangeReview
    PUBLIC = %w[action plan amount_cents currency interval interval_count adjustment_cents effective_at period_ends_at restarts_renewal].freeze
    RESTART = %w[resume switch].freeze
    REPRICE = %w[change switch grant].freeze

    class << self
      def terms(user, action:, plan:, actor:, at:)
        row = Subscription.for(user)
        return unless row&.ongoing?
        return if actor.start_with?("customer:") && action != "cancel" && !Billing.purchase_allowed?(user)
        return if SubscriptionRevocation.blocks_checkout?(user)

        remote = Billing.client.v1.subscriptions.retrieve(row.stripe_subscription_id, { expand: Sync::EXPAND })
        customer = StripeCustomer.for(user)
        return unless customer && stripe_customer_id(remote) == customer.customer_id

        Sync.apply!(remote)
        item = remote.items.data.first
        return unless remote.items.data.one? && !remote.items[:has_more] && item.current_period_end.to_i > Time.current.to_i
        return unless eligible?(row.reload, remote, action, actor) && (item[:quantity] || 1) == 1
        # Stripe can report active while an older invoice is still open.
        if RESTART.include?(action)
          invoices = Billing.client.v1.invoices.list({ subscription: remote.id, customer: customer.customer_id, status: "open", limit: 1 })
          return unless invoices.data.empty?
        end
        source = item.price
        return unless fixed_price?(source)

        target = source
        if REPRICE.include?(action)
          price_id = Billing.price_for(plan)
          return unless price_id && plan != row.plan

          target = Billing.client.v1.prices.retrieve(price_id)
          return unless target.id == price_id && target[:active] != false && fixed_price?(target)
          return unless [target.currency, target.recurring.interval, target.recurring.interval_count] ==
            [source.currency, source.recurring.interval, source.recurring.interval_count]
          return if action == "grant" && target.unit_amount <= source.unit_amount
        end
        return unless row.plan.present?
        adjustment = %w[change switch].include?(action) ? proration(remote, item, target, at, action) : 0
        return if adjustment.nil?

        { "action" => action, "plan" => REPRICE.include?(action) ? plan : row.plan,
          "subscription" => remote.id, "customer" => customer.customer_id, "item" => item.id,
          "source_price" => source.id, "target_price" => target.id, "source_amount_cents" => source.unit_amount,
          "source_plan" => row.plan, "status" => remote.status, "period_start" => item[:current_period_start],
          "amount_cents" => target.unit_amount, "currency" => target.currency,
          "interval" => target.recurring.interval, "interval_count" => target.recurring.interval_count,
          "adjustment_cents" => adjustment, "effective_at" => Time.at(at).utc.iso8601,
          "period_ends_at" => Time.at(item.current_period_end).utc.iso8601, "restarts_renewal" => RESTART.include?(action) }
      end

      def parameters(terms)
        action = terms.fetch("action")
        params = { expand: Sync::EXPAND }
        params[:cancel_at_period_end] = true if action == "cancel"
        params[:cancel_at_period_end] = false if RESTART.include?(action)
        if REPRICE.include?(action)
          params[:items] = [{ id: terms.fetch("item"), price: terms.fetch("target_price") }]
          params[:metadata] = { plan: terms.fetch("plan") }
          params[:proration_behavior] = action == "grant" ? "none" : "create_prorations"
          params[:proration_date] = Time.iso8601(terms.fetch("effective_at")).to_i unless action == "grant"
        end
        params
      end

      private

      def stripe_customer_id(remote)
        remote.customer.is_a?(String) ? remote.customer : remote.customer.id
      end

      def eligible?(row, remote, action, actor)
        return false if remote[:pause_collection] || remote[:schedule] || remote[:pending_update]
        return false if remote.cancel_at && (!remote.cancel_at_period_end || remote.cancel_at != row.current_period_end&.to_i)
        return !row.ending? && row.ongoing? && row.status != "paused" if action == "cancel"
        return false unless %w[active trialing].include?(remote.status) && !row.payment_due?

        case action
        when "change" then !row.ending?
        when "resume", "switch" then row.cancel_at_period_end? && actor.start_with?("customer:")
        when "grant" then row.cancel_at_period_end? && actor.start_with?("admin:")
        else false
        end
      end

      def fixed_price?(price)
        price && price[:unit_amount].is_a?(Integer) && price.unit_amount.positive? &&
          price[:currency].present? && price[:recurring]&.interval.present? && price.recurring.interval_count.to_i.positive? &&
          price.recurring[:usage_type] != "metered" && !price[:transform_quantity]
      end

      def proration(remote, item, target, at, action)
        changes = { items: [{ id: item.id, price: target.id }], proration_date: at, proration_behavior: "create_prorations" }
        changes[:cancel_at_period_end] = false if action == "switch"
        preview = Billing.client.v1.invoices.create_preview({ customer: stripe_customer_id(remote), subscription: remote.id, subscription_details: changes })
        return unless preview.currency == target.currency && preview[:lines] && preview.customer == stripe_customer_id(remote)

        rows = if preview.lines.has_more
          Billing.client.v1.invoices.line_items.list(preview.id, { limit: 100 }).auto_paging_each
        else
          preview.lines.data
        end
        lines = rows.select do |line|
          detail = line[:parent]&.[](:subscription_item_details)
          detail&.[](:proration) && detail[:subscription_item] == item.id && line.period.start == at
        end
        # A second plan change within the same second can have the same
        # item and proration date as already-pending adjustments.
        if lines.any? { |line| line.parent.subscription_item_details[:invoice_item] }
          pending = Billing.client.v1.invoice_items.list({ customer: stripe_customer_id(remote), pending: true, limit: 100 })
            .auto_paging_each.map(&:id).to_set
          lines.reject! { |line| pending.include?(line.parent.subscription_item_details[:invoice_item]) }
        end
        lines.sum do |line|
          return unless line.currency == target.currency
          taxes = Array(line[:taxes]).reject { |tax| tax[:tax_behavior] == "inclusive" }
          line.amount + taxes.sum { |tax| tax.amount } - Array(line[:discount_amounts]).sum { |discount| discount.amount }
        end
      end
    end
  end
end
