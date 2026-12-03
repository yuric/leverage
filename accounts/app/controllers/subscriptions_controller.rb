# The app's billing calls (ADR 0023, FR-021). Only a native session bearer
# of a verified, enabled account is accepted, and every call acts on that
# account alone. Stripe page URLs go into the response and nowhere else.
class SubscriptionsController < ActionController::API
  before_action { response.set_header("Cache-Control", "no-store") }
  before_action :authenticate
  before_action :require_billing, except: :show
  before_action :require_purchase_allowed, only: %i[create_checkout change_plan review confirm]

  rescue_from Stripe::StripeError do |error|
    Rails.logger.warn("Stripe call failed (#{error.class.name}, request #{error.request_id || 'none'})")
    render json: { error: "Stripe could not be reached. Try again." }, status: :bad_gateway
  end

  def show
    render json: { subscription: state }
  end

  def receipts
    body = { receipts: Billing::Receipts.for(@user) }
    settlements = SubscriptionRevocation.environment.where(user: @user).where.not(revoked_at: nil).order(revoked_at: :desc)
    body[:settlements] = settlements.map(&:public_summary) if settlements.any?
    render json: body
  end

  def change_plan
    return problem("Review this subscription before changing it.", :conflict) if reviewed_client?

    plan = params[:plan]
    return problem("Choose one of the plans.", :unprocessable_entity) unless offered?(plan)

    case Billing::Changes.change_plan(@user, plan)
    when :no_subscription then problem("There is no subscription to change.", :conflict)
    when :unavailable then problem("The current subscription cannot change plans.", :conflict)
    when :ending then problem("The subscription is set to end. Subscribe again after it ends.", :conflict)
    else render json: { subscription: state }
    end
  end

  def review
    reviewed = Billing::Changes.quote(@user, action: params[:operation], plan: params[:plan], actor: customer_actor)
    return problem("Refresh your subscription to review the available changes.", :conflict) unless reviewed

    render json: { review: reviewed }
  end

  def confirm
    result = Billing::Changes.confirm(@user, token: params[:token], actor: customer_actor)
    return problem("This review has changed or expired. Review your subscription again.", :conflict) unless result == :changed

    render json: { subscription: state }
  end

  def cancel
    return problem("Review this subscription before cancelling it.", :conflict) if reviewed_client?

    return problem("There is no subscription to cancel.", :conflict) if Billing::Changes.cancel(@user) == :no_subscription

    render json: { subscription: state }
  end

  def create_checkout
    plan = params[:plan]
    return problem("Choose one of the plans.", :unprocessable_entity) unless offered?(plan)

    result = Billing::Checkout.open(@user, plan)
    return problem("This subscription is ending. Try Checkout again after its invoice items are settled.", :conflict) if result == :settling
    return problem("You already have a subscription. Change the plan instead.", :conflict) if result == :subscribed

    render json: { checkout: { url: result.url, plan: result.plan, expires_at: result.expires_at&.utc&.iso8601 } }, status: :created
  end

  def destroy_checkout
    Billing::Checkout.cancel(@user)
    head :no_content
  end

  def create_portal
    flow = params[:flow].presence
    return problem("Unknown portal flow.", :unprocessable_entity) if flow && !Billing::Portal::FLOWS.include?(flow)

    case result = Billing::Portal.open(@user, flow)
    when :no_customer then problem("There is no subscription to manage.", :conflict)
    when :no_subscription then problem("There is no subscription to change or cancel.", :conflict)
    else render json: { portal: { url: result } }, status: :created
    end
  end

  private

  def reviewed_client? = request.headers["X-Leverage-Billing-Review"] == "1"

  def customer_actor = "customer:#{@user.id}"

  # The state the Mac decodes; an active subscription also has its next
  # payment's amount when Stripe can preview it.
  def state
    row = Billing::Changes.reconcile_expiry(@user)
    detailed = reviewed_client?
    if detailed && Billing.configured? && row&.ongoing? && row.amount_cents.nil?
      Billing::Sync.subscription!(row.stripe_subscription_id)
      row.reload
    end
    shown = row&.state || Subscription::NONE
    shown = shown.merge(management: management(row)) if detailed && row
    return shown unless shown[:status] == "active"

    next_payment = Billing::NextPayment.for(@user, row)
    next_payment ? shown.merge(next_payment: next_payment) : shown
  end

  def management(row)
    date = row.cancel_at || row.current_period_end
    condition = if row.ended?
      "ended"
    elsif row.status == "paused" || row.collection_paused?
      "paused"
    elsif row.cancel_at && (!row.cancel_at_period_end? || row.cancel_at != row.current_period_end)
      "custom_end"
    elsif row.payment_due? || %w[past_due unpaid].include?(row.status)
      "payment_due"
    elsif row.plan.nil? || !row.current_period_end || !row.ongoing?
      "review"
    elsif row.ending?
      "ending"
    else
      "renewing"
    end
    { condition: condition, ends_on: (row.ending? ? date&.utc&.iso8601 : nil), date: date&.utc&.iso8601, amount_cents: row.amount_cents, currency: row.currency,
      interval: row.interval, interval_count: row.interval_count }.compact
  end

  # Checkout and Change plan accept only a plan that is offered now.
  def offered?(plan)
    plan.is_a?(String) && Plan.offered.exists?(key: plan)
  end

  def authenticate
    match = /\ABearer (\S+)\z/i.match(request.authorization.to_s)
    @user = UserSession.lookup(match && match[1], "native")&.user
    problem("Sign in to Leverage again.", :unauthorized) unless @user
  end

  def require_billing
    problem("Subscriptions are not available yet.", :service_unavailable) unless Billing.configured?
  end

  # Opening or reopening a Checkout and changing the plan start a purchase,
  # which BILLING_PURCHASE_ACCOUNTS may pause for this account. The Mac
  # shows the service's 503 as subscriptions not being available.
  def require_purchase_allowed
    return if Billing.purchase_allowed?(@user)
    return if action_name == "review" && params[:operation] == "cancel"
    if action_name == "confirm"
      review = SubscriptionReview.find_by(id: params[:token].to_s, user: @user, actor: customer_actor, livemode: Billing.livemode?)
      return if review&.terms&.fetch("action") == "cancel"
    end

    render json: { error: "Subscriptions are not available right now.", code: "purchases_paused" }, status: :service_unavailable
  end

  def problem(message, status)
    render json: { error: message }, status: status
  end
end
