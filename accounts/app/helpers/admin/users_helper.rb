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

      return ["#{plan.name}, ending", []] if subscription.ending?
      return [plan.name, []] unless admin_billing?

      plans = admin_plans.select { |record| record.offered && record.key != plan.key }.map { |record| [record.name, record.key] }
      [plan.name, plans + [["No plan", "none"]]]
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
