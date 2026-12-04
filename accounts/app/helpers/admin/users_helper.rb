module Admin
  module UsersHelper
    def admin_role_options(user)
      return [["Admin", "admin"]] if user.id == current_admin.id

      [["User", "user"], ["Admin", "admin"]]
    end

    # The row's number of live apps (AD-4), or a dash when the hosting
    # service gave none.
    def admin_live_apps(counts, user)
      count = counts&.dig(user.hosting_account_id)
      count.is_a?(Integer) ? number_with_delimiter(count) : "—"
    end

    def admin_plan_control(user)
      subscription = user.subscriptions.find { |record| record.livemode == Billing.livemode? }
      return ["No subscription", []] unless subscription&.ongoing?
      plan = admin_plans.find { |record| record.key == subscription.plan }
      return ["Unknown plan", []] unless plan

      label = subscription.ending? ? "#{plan.name}, ending" : plan.name
      return [label, []] unless admin_billing?
      candidates = admin_plans.select { |record| record.offered && record.key != plan.key }
      in_good_standing = %w[active trialing].include?(subscription.status) &&
        !subscription.payment_due? && !subscription.collection_paused?
      ordinary_end = subscription.cancel_at_period_end? &&
        (!subscription.cancel_at || subscription.cancel_at == subscription.current_period_end)
      if subscription.grant_funded_plan && subscription.grant_ends_at&.future?
        plans = []
        if in_good_standing && (!subscription.ending? || ordinary_end)
          plans << ["Return to paid plan", Admin::UsersController::RETURN_TO_PAID]
        end
        plans << ["End at period end", "none"] unless subscription.ending? || subscription.status == "paused" || subscription.collection_paused?
        return [label, plans]
      end
      if subscription.ending?
        return [label, []] unless ordinary_end && in_good_standing && subscription.current_period_end&.future?
        # The review checks Stripe's actual source and target prices. Older
        # local snapshots can be missing the former price's amount.
        if subscription.amount_cents && subscription.currency
          currency = subscription.currency
          catalog_amount = Plan.amount_from_stripe(subscription.amount_cents, currency)
          candidates = candidates.select { |record| record.currency == currency && (!catalog_amount || record.amount_cents > catalog_amount) }
        end
        return [label, candidates.map { |record| ["Complimentary upgrade to #{record.name}", record.key] }]
      end
      plans = in_good_standing ? candidates.map { |record| [record.name, record.key] } : []
      plans << ["End at period end", "none"] unless subscription.status == "paused" || subscription.collection_paused?
      [label, plans]
    end

    def admin_price(subscription)
      return "Unavailable" unless subscription.amount_cents && subscription.currency && subscription.interval
      interval = admin_billing_interval(subscription.interval, subscription.interval_count || 1)
      price = Plan.stripe_amount_text(subscription.amount_cents, subscription.currency, with_currency: true)
      "#{price} per #{interval}"
    end

    def admin_billing_interval(interval, count)
      count == 1 ? interval : pluralize(count, interval)
    end

    def admin_billing_date(date)
      date ? admin_sign_in_time(date) : "Unavailable"
    end

    def admin_payment_method(subscription)
      return "Unavailable" unless subscription.payment_method_kind
      kind = subscription.payment_method_kind.humanize
      return kind unless subscription.card_last4
      "#{kind} · #{subscription.card_brand.to_s.capitalize} ending in #{subscription.card_last4} · " \
        "expires #{subscription.card_exp_month}/#{subscription.card_exp_year}"
    end

    def admin_billing?
      @admin_billing = Billing.configured? if @admin_billing.nil?
      @admin_billing
    end

    # Every plan, read once per page.
    def admin_plans
      @admin_plans ||= Plan.ordered.to_a
    end

    def admin_sign_in_time(time)
      return "Never" unless time

      tag.time(time.utc.strftime("%b %-d, %Y, %H:%M UTC"), datetime: time.iso8601)
    end

    def admin_page_range(page, matched_count, page_count)
      return if page_count.zero?

      first = (page - 1) * Admin::UsersController::PAGE_SIZE + 1
      "#{number_with_delimiter(first)}–#{number_with_delimiter(first + page_count - 1)} of #{number_with_delimiter(matched_count)}"
    end

    def admin_field_error(field, id = "error-#{field}")
      message = @errors&.[](field)
      tag.p(message, id: id, class: "field-error", role: "status") if message.present?
    end

    def admin_field_validity(field, id = "error-#{field}")
      return {} if @errors&.[](field).blank?

      { invalid: true, describedby: id }
    end
  end
end
