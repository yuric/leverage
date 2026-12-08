# The app's billing calls (ADR 0023, FR-021). Only a native session bearer
# of a verified, enabled account is accepted, and every call acts on that
# account alone. Stripe page URLs go into the response and nowhere else.
class SubscriptionsController < ActionController::API
  include BillingRequestLimits

  # Requests of one account that may reach Stripe, per RequestLimit::WINDOW.
  # Every call counts against STRIPE_LIMIT before it runs, a new one
  # included, except those in METERED_ELSEWHERE, which the app repeats and
  # which have allowances of their own, so that reading never uses up the
  # allowance of Checkout, the portal and changes:
  #
  # - a review counts against REVIEW_LIMIT;
  # - the receipts count against READ_LIMIT under their own scope: the app
  #   reads them again each time the subscription answers;
  # - the state read and the Checkout poll count against READ_LIMIT, once
  #   per request and only when the request is about to reach Stripe, since
  #   the app reads the state each time it comes to the front and every 5
  #   minutes, and polls an open Checkout every 3 seconds. The missed-webhook
  #   reread is not counted: it is bounded to once every 30 seconds on its
  #   own (Billing::Reread).
  #
  # A confirmation counts too: a Stripe failure leaves its review usable, so
  # one review could otherwise be confirmed again and again.
  REVIEW_LIMIT = 30
  READ_LIMIT = 120
  METERED_ELSEWHERE = %i[show checkout receipts review].freeze
  CUSTOMER_OPERATIONS = %w[change switch resume cancel return_to_paid].freeze

  class Limited < StandardError
    attr_reader :scope

    def initialize(scope)
      @scope = scope
      super("#{scope} limit reached")
    end
  end

  before_action { response.set_header("Cache-Control", "no-store") }
  before_action :authenticate
  before_action :require_billing, except: :show
  before_action :require_purchase_allowed, only: %i[create_checkout change_plan review confirm]
  before_action -> { limit!(STRIPE_SCOPE, STRIPE_LIMIT) }, except: METERED_ELSEWHERE

  rescue_from Stripe::StripeError do |error|
    Rails.logger.warn("Stripe call failed (#{error.class.name}, request #{error.request_id || 'none'})")
    render json: { error: "Stripe could not be reached. Try again." }, status: :bad_gateway
  end

  # The app shows a 429 as a call that failed, and keeps what it shows.
  rescue_from(Limited) { |error| refuse_billing_request(error.scope, @user) }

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

    render json: { subscription: state(metered: true) }
  end

  def receipts
    limit!("billing/stripe-receipts", READ_LIMIT)
    body = { receipts: Billing::Receipts.for(@user) }
    settlements = SubscriptionRevocation.environment.where(user: @user).where.not(revoked_at: nil).order(revoked_at: :desc)
    body[:settlements] = settlements.map(&:public_summary) if settlements.any?
    render json: body
  end

  def change_plan
    return problem("Review this subscription before changing it.", :conflict) if reviewed_client?

    plan = params[:plan]
    return problem("Choose one of the plans.", :unprocessable_entity) unless offered?(plan)

    case result = Billing::Changes.change_plan(@user, plan)
    when :no_subscription then problem("There is no subscription to change.", :conflict)
    when :unavailable then problem("The current subscription cannot change plans.", :conflict)
    when :ending then problem("The subscription is set to end. Subscribe again after it ends.", :conflict)
    when Billing::Changes::NotPaid then upgrade_not_paid(result)
    else render json: { subscription: state }
    end
  end

  def review
    operation = params[:operation]
    return problem("Choose a subscription action.", :unprocessable_entity) unless CUSTOMER_OPERATIONS.include?(operation)
    if %w[change switch].include?(operation) && !offered?(params[:plan])
      return problem("Choose one of the plans.", :unprocessable_entity)
    end
    limit!("subscription-review", REVIEW_LIMIT)
    reviewed = Billing::Changes.quote(@user, action: params[:operation], plan: params[:plan], actor: customer_actor)
    return problem("Refresh your subscription to review the available changes.", :conflict) unless reviewed

    render json: { review: reviewed }
  end

  def confirm
    result = Billing::Changes.confirm(@user, token: params[:token], actor: customer_actor)
    return upgrade_not_paid(result) if result.is_a?(Billing::Changes::NotPaid)
    return problem("This review has changed or expired. Review your subscription again.", :conflict) unless result == :changed

    render json: { subscription: state }
  end

  def cancel
    return problem("Review this subscription before cancelling it.", :conflict) if reviewed_client?

    case Billing::Changes.cancel(@user)
    when :no_subscription then problem("There is no subscription to cancel.", :conflict)
    when :pending_update
      render json: { error: "An upgrade is waiting for payment. Finish or wait for it before cancelling.",
        code: "upgrade_pending" }, status: :conflict
    when :unavailable then problem("The subscription is being settled. Try again shortly.", :conflict)
    else render json: { subscription: state }
    end
  end

  def create_checkout
    plan = params[:plan]
    return problem("Choose one of the plans.", :unprocessable_entity) unless offered?(plan)

    result = Billing::Checkout.open(@user, plan)
    if result == :settling
      return render json: { error: "This subscription is ending. Try Checkout again after its invoice items are settled.",
        code: "subscription_settling" }, status: :conflict
    end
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
    limit_read! if attempt && Billing::Checkout.reads_stripe?(attempt)
    status = Billing::Checkout.status(attempt) if attempt
    render json: { checkout: status && described(attempt, status) }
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

    attempt, status = Billing::Checkout.cancel_attempt(@user, attempt.public_id)
    return problem("There is no such Checkout.", :not_found) unless attempt

    render json: { checkout: described(attempt, status) }
  end

  def create_portal
    flow = params[:flow].presence
    return problem("Unknown portal flow.", :unprocessable_entity) if flow && !Billing::Portal::FLOWS.include?(flow)

    case result = Billing::Portal.open(@user, flow)
    when :grant_portal_unavailable
      render json: { error: "The billing portal is unavailable during your complimentary upgrade. Contact support for help.",
        code: "portal_unavailable_during_grant" }, status: :conflict
    when :no_customer then problem("There is no subscription to manage.", :conflict)
    when :no_subscription then problem("There is no subscription to change or cancel.", :conflict)
    when :flow_unavailable
      render json: { error: "That billing portal page is not available. Open the billing portal without it.",
        code: "portal_flow_unavailable" }, status: :unprocessable_entity
    else render json: { portal: { url: result } }, status: :created
    end
  end

  private

  def reviewed_client? = request.headers["X-Leverage-Billing-Review"] == "1"

  def customer_actor = "customer:#{@user.id}"

  # The state the Mac decodes; an active subscription also has its next
  # payment's amount when Stripe can preview it. A metered read (the state
  # read itself, not the answer of a change, which its own call counted)
  # counts against READ_LIMIT before each of the three things that take it
  # to Stripe: a period that ended, a subscription with no start date, and
  # the next payment's preview. The missed-webhook reread before them is
  # bounded on its own and not counted.
  def state(metered: false)
    detailed = reviewed_client?
    row = snapshot(detailed, metered)
    shown = row&.state || Subscription::NONE
    shown = shown.merge(management: management(row)) if detailed && row
    return shown unless shown[:status] == "active"

    limit_read! if metered && Billing.configured? && StripeCustomer.for(@user)
    next_payment = Billing::NextPayment.for(@user, row)
    next_payment ? shown.merge(next_payment: next_payment) : shown
  end

  # A read serves its last known state through provider outages. Checkout
  # and mutations still require the live confirmation before proceeding.
  # An owner whose state may lag a missed webhook is read from Stripe
  # again first, at most once every 30 seconds (Billing::Reread). That
  # bound is its own: the reread is not counted against READ_LIMIT.
  def snapshot(detailed, metered)
    Billing::Reread.settle(@user)
    limit_read! if metered && Billing.configured? && Billing::Changes.expired?(Subscription.for(@user))
    row = Billing::Changes.reconcile_expiry(@user)
    if detailed && Billing.configured? && row&.ongoing? && row.started_at.nil?
      limit_read! if metered
      Billing::Sync.subscription!(row.stripe_subscription_id)
      row.reload
    end
    row
  rescue Stripe::StripeError => error
    Rails.logger.warn("Subscription refresh failed (#{error.class.name}, request #{error.request_id || 'none'})")
    Subscription.for(@user)
  rescue Billing::Sync::Stale
    # Concurrent writers kept replacing the snapshot; the saved row stands.
    Rails.logger.warn("Subscription refresh failed (snapshot kept changing)")
    Subscription.for(@user)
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
    funded = row.grant_funded_plan if row.grant_ends_at&.future? && row.ongoing?
    { condition: condition, grant_funded_plan: funded, grant_ends_at: (row.grant_ends_at.utc.iso8601 if funded), ends_on: (row.ending? ? date&.utc&.iso8601 : nil), date: date&.utc&.iso8601, amount_cents: row.amount_cents, currency: row.currency,
      interval: row.interval, interval_count: row.interval_count }.compact
  end

  # A missing attempt's session was paid before Stripe stopped holding it
  # (an open one Stripe stopped holding is marked expired instead), so the
  # app, which knows no other status, is told it is complete.
  def described(attempt, status)
    status = "complete" if status.to_s == "missing"
    { id: attempt.public_id, plan: attempt.plan, expires_at: attempt.expires_at&.utc&.iso8601, status: status }
  end

  # The account's attempt whose public id the `attempt` parameter is, or nil.
  def named_attempt
    id = params[:attempt]
    return unless id.is_a?(String) && id.match?(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)

    CheckoutAttempt.current_environment.find_by(user: @user, public_id: id)
  end

  # Checkout and Change plan accept only a plan that is offered now.
  def offered?(plan)
    plan.is_a?(String) && Plan.offered.exists?(key: plan)
  end

  def limit!(scope, maximum)
    raise Limited, scope unless billing_request_allowed?(scope, maximum, @user)
  end

  # Once per request: a read that syncs and previews is one read.
  def limit_read!
    return if @read_counted

    limit!("billing/stripe-read", READ_LIMIT)
    @read_counted = true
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
    return if action_name == "review" && %w[cancel return_to_paid].include?(params[:operation])
    if action_name == "confirm"
      review = SubscriptionReview.for_confirmation(@user, params[:token], actor: customer_actor)
      return if %w[cancel return_to_paid].include?(review&.terms&.fetch("action"))
    end

    render json: { error: "Subscriptions are not available right now.", code: "purchases_paused" }, status: :service_unavailable
  end

  def problem(message, status)
    render json: { error: message }, status: status
  end

  # The upgrade was not charged, so the plan is unchanged and nothing on it
  # is due (ADR 0053): no payment due is recorded and the answer is 402.
  def upgrade_not_paid(result)
    if result.needs_authentication
      code = "upgrade_needs_authentication"
      message = "Your bank needs you to confirm this payment. Your plan changes once it is paid."
    else
      code = "upgrade_payment_failed"
      message = if result.invoice_url
        "Your payment didn't go through, so your plan hasn't changed. Update your payment method, then pay on Stripe's page."
      else
        "Your payment didn't go through, so your plan hasn't changed. Update your payment method, then try again later."
      end
    end
    render json: { error: message, code: code, invoice_url: result.invoice_url }, status: :payment_required
  end
end
