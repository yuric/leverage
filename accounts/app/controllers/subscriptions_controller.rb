# The app's billing calls (ADR 0023, FR-021). Only a native session bearer
# of a verified, enabled account is accepted, and every call acts on that
# account alone. Stripe page URLs go into the response and nowhere else.
class SubscriptionsController < ActionController::API
  before_action { response.set_header("Cache-Control", "no-store") }
  before_action :authenticate
  before_action :require_billing, except: :show

  rescue_from Stripe::StripeError do |error|
    Rails.logger.warn("Stripe call failed (#{error.class.name}, request #{error.request_id || 'none'})")
    render json: { error: "Stripe could not be reached. Try again." }, status: :bad_gateway
  end

  def show
    render json: { subscription: Subscription.state_for(@user) }
  end

  def create_checkout
    plan = params[:plan]
    return problem("Choose starter, plus or pro.", :unprocessable_entity) unless Billing::PLANS.include?(plan)

    result = Billing::Checkout.open(@user, plan)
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

  def authenticate
    match = /\ABearer (\S+)\z/i.match(request.authorization.to_s)
    @user = UserSession.lookup(match && match[1], "native")&.user
    problem("Sign in to Leverage again.", :unauthorized) unless @user
  end

  def require_billing
    problem("Subscriptions are not available yet.", :service_unavailable) unless Billing.configured?
  end

  def problem(message, status)
    render json: { error: message }, status: status
  end
end
