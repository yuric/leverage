# The app's billing calls (ADR 0023, FR-021). Only a native session bearer
# of a verified, enabled account is accepted, and every call acts on that
# account alone. Stripe page URLs go into the response and nowhere else.
class SubscriptionsController < ActionController::API
  before_action { response.set_header("Cache-Control", "no-store") }
  before_action :authenticate
  before_action :require_billing, except: :show
  before_action :require_purchase_allowed, only: %i[create_checkout change_plan]

  rescue_from Stripe::StripeError do |error|
    Rails.logger.warn("Stripe call failed (#{error.class.name}, request #{error.request_id || 'none'})")
    render json: { error: "Stripe could not be reached. Try again." }, status: :bad_gateway
  end

  # Another Checkout call of the same owner got in first. The app shows
  # the 503 as it does a paused purchase, and its next call goes on.
  rescue_from Billing::Checkout::Busy do
    response.set_header("Retry-After", "1")
    render json: { error: "Subscriptions are not available right now." }, status: :service_unavailable
  end

  # Without its Stripe key the service reads as the sandbox and would
  # answer none for an owner whose subscription is live, which the app
  # would keep as the truth. It answers 503 instead, which the app takes
  # as a read that failed. The key alone says the environment: the read
  # answers the stored subscription without the webhook secret.
  def show
    return require_billing if Billing.secret_key.blank? && StripeCustomer.exists?(user: @user, livemode: true)

    render json: { subscription: state }
  end

  def receipts
    render json: { receipts: Billing::Receipts.for(@user) }
  end

  def change_plan
    plan = params[:plan]
    return problem("Choose one of the plans.", :unprocessable_entity) unless offered?(plan)

    case Billing::Changes.change_plan(@user, plan)
    when :no_subscription then problem("There is no subscription to change.", :conflict)
    when :ending then problem("The subscription is set to end. Subscribe again after it ends.", :conflict)
    else render json: { subscription: state }
    end
  end

  def cancel
    return problem("There is no subscription to cancel.", :conflict) if Billing::Changes.cancel(@user) == :no_subscription

    render json: { subscription: state }
  end

  def create_checkout
    plan = params[:plan]
    return problem("Choose one of the plans.", :unprocessable_entity) unless offered?(plan)

    result = Billing::Checkout.open(@user, plan)
    return problem("You already have a subscription. Change the plan instead.", :conflict) if result == :subscribed

    render json: { checkout: { id: result.attempt, url: result.url, plan: result.plan, expires_at: result.expires_at&.utc&.iso8601 } },
      status: :created
  end

  # Whether one Checkout attempt the app opened is still open (FR-010). The
  # app names it by the id Checkout answered; an older build names it by
  # the plan and expiry instead. It reads and changes nothing: a row still
  # open past its expiry by this clock is read from Stripe, and the webhook
  # or the next Checkout call records it. An attempt this account has no
  # row for, or that a plan and expiry cannot tell from another, is
  # answered as none rather than guessed.
  def checkout
    if params.key?(:attempt)
      attempt = named_attempt
    else
      plan = params[:plan]
      expires_at = begin
        Time.iso8601(params[:expires_at].to_s)
      rescue ArgumentError
        nil
      end
      return problem("Name the Checkout by its plan and expiry.", :unprocessable_entity) unless plan.is_a?(String) && expires_at

      matches = CheckoutAttempt.current_environment.where(user: @user, plan: plan, expires_at: expires_at).limit(2).to_a
      attempt = matches.sole if matches.one?
    end
    render json: { checkout: attempt && described(attempt, checkout_status(attempt)) }
  end

  # Cancel of released Mac builds: expires whichever session is open.
  def destroy_checkout
    Billing::Checkout.cancel(@user)
    head :no_content
  end

  # Cancel of one attempt, named by the id Checkout answered (FR-010). It
  # expires that attempt's session while it is the open one, so a waiting
  # sheet never ends a newer Checkout, and answers what became of it:
  # expired, or complete when a payment won the race. A server without
  # this route answers 404, as it does an attempt this account has no row
  # for, and the app then cannot confirm the Cancel.
  def cancel_checkout_attempt
    attempt = named_attempt
    return problem("There is no such Checkout.", :not_found) unless attempt

    attempt = Billing::Checkout.cancel_attempt(@user, attempt.public_id)
    return problem("There is no such Checkout.", :not_found) unless attempt

    render json: { checkout: described(attempt, attempt.status) }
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

  # The state the Mac decodes; an active subscription also has its next
  # payment's amount when Stripe can preview it.
  def state
    row = Subscription.for(@user)
    shown = row&.state || Subscription::NONE
    return shown unless shown[:status] == "active"

    next_payment = Billing::NextPayment.for(@user, row)
    next_payment ? shown.merge(next_payment: next_payment) : shown
  end

  def described(attempt, status)
    { id: attempt.public_id, plan: attempt.plan, expires_at: attempt.expires_at&.utc&.iso8601, status: status }
  end

  # The account's attempt whose public id the `attempt` parameter is, or nil.
  def named_attempt
    id = params[:attempt]
    return unless id.is_a?(String) && id.match?(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)

    CheckoutAttempt.current_environment.find_by(user: @user, public_id: id)
  end

  def checkout_status(attempt)
    return attempt.status unless attempt.status == "open" && attempt.stripe_session_id
    return attempt.status if attempt.expires_at && attempt.expires_at > Time.current

    Billing.client.v1.checkout.sessions.retrieve(attempt.stripe_session_id).status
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

    render json: { error: "Subscriptions are not available right now.", code: "purchases_paused" }, status: :service_unavailable
  end

  def problem(message, status)
    render json: { error: message }, status: status
  end
end
