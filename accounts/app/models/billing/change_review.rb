module Billing
  # Builds the same set of terms for display and for the last check before a
  # write. Pinning Stripe's proration_date makes the two amounts comparable.
  #
  # A customer's upgrade, a change or switch to a Price with a higher unit
  # amount, is charged when it is made (ADR 0053): Stripe invoices this
  # change's prorations at once and applies the new Price only once that
  # invoice is paid. Its adjustment is then the amount charged now
  # (charged_now). Any other adjustment, an admin's change included
  # (FR-097), is on the next payment.
  module ChangeReview
    PUBLIC = %w[action plan amount_cents currency interval interval_count adjustment_cents charged_now effective_at period_ends_at restarts_renewal was_ending equivalent_archived_price classic_grant].freeze
    RESTART = %w[resume switch].freeze
    REPRICE = %w[change switch grant].freeze

    class << self
      # Classic billing credits the current item, even when an admin gave
      # its extra value away. Keep the actual funded Price on that object.
      def funded_price(remote)
        metadata = remote[:metadata]
        return if remote[:billing_mode]&.[](:type) == "flexible" || !metadata
        cutoff = metadata[:leverage_grant_until].to_i
        return unless cutoff.positive?
        # Clock passage alone cannot prove Stripe renewed the paid term.
        return if remote.items.data.first&.[](:current_period_start).to_i >= cutoff

        metadata[:leverage_funded_price].presence
      end

      def terms(user, action:, plan:, actor:, at:)
        row = Subscription.for(user)
        return unless row&.ongoing?
        return if actor.start_with?("customer:") && !%w[cancel return_to_paid].include?(action) && !Billing.purchase_allowed?(user)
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

        funded = funded_price(remote)
        return if funded && %w[change switch].include?(action)
        target = source
        if action == "return_to_paid"
          return unless funded && Billing.plan_for_price(funded)

          target = Billing.client.v1.prices.retrieve(funded)
          return unless target.id == funded && fixed_price?(target)
          if target[:active] == false
            inline = RestoredSubscriptionPrice.definition(target)
            return unless inline && [target.currency, target.recurring.interval, target.recurring.interval_count] ==
              [source.currency, source.recurring.interval, source.recurring.interval_count]
          end
          plan = Billing.plan_for_price(funded)
        elsif REPRICE.include?(action)
          price_id = Billing.price_for(plan)
          return unless price_id && plan != row.plan

          target = Billing.client.v1.prices.retrieve(price_id)
          return unless target.id == price_id && target[:active] != false && fixed_price?(target)
          return unless [target.currency, target.recurring.interval, target.recurring.interval_count] ==
            [source.currency, source.recurring.interval, source.recurring.interval_count]
          return if action == "grant" && target.unit_amount <= source.unit_amount
          Portal.verify_classic_grant! if action == "grant" && remote[:billing_mode]&.[](:type) != "flexible"
        end
        return unless row.plan.present?
        adjustment = %w[change switch].include?(action) ? proration(remote, item, target, at, action) : 0
        return if adjustment.nil?

        { "action" => action, "plan" => (REPRICE.include?(action) || action == "return_to_paid") ? plan : row.plan,
          "subscription" => remote.id, "customer" => customer.customer_id, "item" => item.id,
          "source_price" => source.id, "target_price" => target.id, "source_amount_cents" => source.unit_amount,
          "equivalent_archived_price" => !inline.nil?, "inline_price" => inline,
          "funded_price" => funded || (RestoredSubscriptionPrice.source_for(source.id) if action == "grant"), "classic_grant" => action == "grant" && remote[:billing_mode]&.[](:type) != "flexible",
          "was_ending" => row.ending?, "source_plan" => row.plan, "status" => remote.status, "period_start" => item[:current_period_start],
          "amount_cents" => target.unit_amount, "currency" => target.currency,
          "interval" => target.recurring.interval, "interval_count" => target.recurring.interval_count,
          "adjustment_cents" => adjustment, "charged_now" => actor.start_with?("customer:") && upgrade?(action, source, target),
          "effective_at" => Time.at(at).utc.iso8601,
          "period_ends_at" => Time.at(item.current_period_end).utc.iso8601, "restarts_renewal" => RESTART.include?(action) }
      end

      def parameters(terms)
        action = terms.fetch("action")
        params = { expand: Sync::EXPAND }
        params[:cancel_at_period_end] = true if action == "cancel"
        params[:cancel_at_period_end] = false if RESTART.include?(action)
        if REPRICE.include?(action) || action == "return_to_paid"
          params[:items] = [{ id: terms.fetch("item"), price: terms.fetch("target_price") }]
          params[:metadata] = { plan: terms.fetch("plan") }
          if (inline = terms["inline_price"])
            params[:items] = [{ id: terms.fetch("item"), price_data: inline }]
            params[:metadata].merge!(leverage_restored_price: terms.fetch("target_price"),
              leverage_restored_terms: RestoredSubscriptionPrice.fingerprint(inline))
          end
          if terms.fetch("classic_grant")
            params[:metadata].merge!(leverage_funded_price: terms["funded_price"] || terms.fetch("source_price"),
              leverage_grant_until: Time.iso8601(terms.fetch("period_ends_at")).to_i.to_s)
          elsif action == "return_to_paid"
            params[:metadata].merge!(leverage_funded_price: "", leverage_grant_until: "")
          end
          if %w[grant return_to_paid].include?(action)
            params[:proration_behavior] = "none"
          elsif terms.fetch("charged_now")
            # Stripe keeps the items, the restart and the metadata as a
            # pending update until the invoice is paid, and drops them when
            # it is not paid within about 23 hours.
            params[:proration_behavior] = "always_invoice"
            params[:payment_behavior] = "pending_if_incomplete"
            params[:proration_date] = Time.iso8601(terms.fetch("effective_at")).to_i
          else
            params[:proration_behavior] = "create_prorations"
            params[:proration_date] = Time.iso8601(terms.fetch("effective_at")).to_i
          end
        end
        params
      end

      private

      # Change review has already required the same currency and interval.
      # Only a change or a switch carries a proration; a restored inline
      # Price comes only with return_to_paid, which is never charged now.
      def upgrade?(action, source, target)
        %w[change switch].include?(action) && target.unit_amount > source.unit_amount
      end

      def stripe_customer_id(remote)
        remote.customer.is_a?(String) ? remote.customer : remote.customer.id
      end

      def eligible?(row, remote, action, actor)
        return false if remote[:pause_collection] || remote[:schedule] || remote[:pending_update]
        return false if remote.cancel_at && (!remote.cancel_at_period_end || remote.cancel_at != row.current_period_end&.to_i)
        return !row.ending? && row.ongoing? && row.status != "paused" if action == "cancel"
        return false unless %w[active trialing].include?(remote.status) && !row.payment_due?

        case action
        when "return_to_paid" then funded_price(remote).present?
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

      def proration_details(line)
        parent = line[:parent]
        parent&.[](:subscription_item_details) || parent&.[](:invoice_item_details)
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
          detail = proration_details(line)
          next unless detail&.[](:proration) && line.period.start == at

          # Endive's invoice_item_details identifies the subscription only.
          # We have already verified that it contains exactly one item.
          if line.parent[:subscription_item_details]
            detail[:subscription_item] == item.id
          else
            detail[:subscription] == remote.id
          end
        end
        # A second plan change within the same second can have the same
        # item and proration date as already-pending adjustments.
        if lines.any? { |line| proration_details(line)[:invoice_item] }
          pending = Billing.client.v1.invoice_items.list({ customer: stripe_customer_id(remote), pending: true, limit: 100 })
            .auto_paging_each.map(&:id).to_set
          lines.reject! { |line| pending.include?(proration_details(line)[:invoice_item]) }
        end
        return if lines.empty? && remote.status != "trialing" && item.price.unit_amount != target.unit_amount

        lines.sum do |line|
          return unless line.currency == target.currency
          taxes = Array(line[:taxes]).reject { |tax| tax[:tax_behavior] == "inclusive" }
          line.amount + taxes.sum { |tax| tax.amount } - Array(line[:discount_amounts]).sum { |discount| discount.amount }
        end
      end
    end
  end
end
