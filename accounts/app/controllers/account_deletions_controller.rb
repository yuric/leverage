class AccountDeletionsController < ApplicationController
  include BillingRequestLimits
  include PasswordLimits

  CONFIRMATION = "delete".freeze
  NO_PORTAL = "Leverage has no Stripe billing for this account to open.".freeze
  GRANT_PORTAL = "The billing portal is unavailable during your complimentary upgrade. Contact support for help.".freeze
  PORTAL_FAILED = "Leverage couldn't open Stripe's billing portal. Try again in a few minutes.".freeze

  def new
    return head :not_acceptable if native_request?
    @user = current_session&.user
    redirect_to new_session_path unless @user
  end

  # A session alone cannot delete the account: the request also carries the
  # current password and an explicit confirmation. Wrong passwords share the
  # sign-in failure allowances, the address's and, without the account's
  # device token, the account's (PasswordLimits), so a session cannot guess
  # faster than sign-in. A
  # right one starts a deletion that may ask Stripe, so it counts against
  # the account's billing allowance first.
  def create
    user_session = current_session
    unless user_session
      return problem("Sign in to Leverage again.", :unauthorized) if native_request?
      return redirect_to new_session_path, status: :see_other
    end
    password = account_fields(:account_deletion, :password)[:password]
    unless params.dig(:account_deletion, :confirmation) == CONFIRMATION
      return problem("Confirm that you want to delete your Leverage account.")
    end

    # The rate limit's counter lock covers the password check only: the
    # deletion may wait on Stripe, and must not hold a lock meanwhile.
    digest = false
    device_token = presented_device_token(:account_deletion)
    return unless limit_password_attempt(user_session.user.email_address, device_token) do
      digest = User.confirm_password(user_session.user, password)
    end
    if digest && Billing.configured? && !billing_request_allowed?(STRIPE_SCOPE, STRIPE_LIMIT, user_session.user)
      return refuse_billing_request(STRIPE_SCOPE, user_session.user)
    end
    outcome = digest && User.delete_confirmed(user_session, digest)
    return problem("Check your password.", :forbidden) unless outcome
    if outcome == :last_admin
      return refuse("You are the only admin. Make another account an admin before deleting yours.", "last_admin", :forbidden)
    end
    return refuse(User::SUBSCRIPTION_RUNNING, "subscription_running", :conflict, portal: true, web: User::SUBSCRIPTION_RUNNING_WEB) if outcome == :subscription_running
    return refuse(User::SUBSCRIPTION_PENDING, "subscription_running", :conflict, portal: true, web: User::SUBSCRIPTION_PENDING_WEB) if outcome == :subscription_pending
    if outcome == :billing_unavailable
      response.set_header("Retry-After", "60")
      return refuse(User::BILLING_UNAVAILABLE, "billing_unavailable", :service_unavailable)
    end
    # A live Checkout a sandbox-key service cannot expire: no deadline is
    # known, so the wait is a long one. The code is the Mac's.
    if outcome == :checkout_live
      response.set_header("Retry-After", "3600")
      return refuse(User::LIVE_CHECKOUT_OPEN, "billing_unavailable", :service_unavailable)
    end
    # The Mac never shows a billing_unavailable text: it keeps its own line
    # for every one (FR-086), so this text speaks only to the web page.
    if outcome == :checkout_elsewhere
      until_closed = Billing::Checkout.sandbox_open_until(user_session.user)
      response.set_header("Retry-After", [until_closed.to_i - Time.current.to_i, 60].max.to_s)
      return refuse(User::CHECKOUT_ELSEWHERE, "billing_unavailable", :service_unavailable)
    end

    # The deleted address is not kept for auditing. AccountDeletionLog has
    # already logged the account's ID and time, for a database restore.
    Rails.logger.info("Account deleted on request of its owner")
    if native_request?
      head :no_content
    else
      reset_session
      cookies.delete(COOKIE, secure: Rails.env.production?)
      redirect_to new_session_path, notice: "Your Leverage account is deleted. A confirmation is on its way to your email.",
        status: :see_other
    end
  end

  # Stripe's billing portal at its front page, offered when a running or
  # pending subscription refuses the deletion: it lists every subscription of
  # the Customer, including one the service keeps no row of, which neither
  # Cancel subscription nor the admin's End at period end can reach. The
  # same portal session the app opens (Billing::Portal), with no flow;
  # nothing is cancelled here. The form's POST is answered with this
  # service's own page, which then opens the portal: the policy's
  # form-action 'self' would refuse a redirect of the POST to Stripe. It
  # counts against the account's billing allowance, as the app's portal does.
  def portal
    return head :not_acceptable if native_request?
    user = current_session&.user
    return redirect_to new_session_path, status: :see_other unless user
    return problem(PORTAL_FAILED, :service_unavailable) unless Billing.configured?
    return refuse_billing_request(STRIPE_SCOPE, user) unless billing_request_allowed?(STRIPE_SCOPE, STRIPE_LIMIT, user)

    url = Billing::Portal.open(user, nil)
    return problem(NO_PORTAL, :conflict) if url == :no_customer
    return problem(GRANT_PORTAL, :conflict) if url == :grant_portal_unavailable
    return problem(PORTAL_FAILED, :bad_gateway) unless url.is_a?(String) && url.start_with?("https://")

    @portal_url = url
    render :portal
  rescue Stripe::StripeError, Billing::NotConfigured => error
    Rails.logger.warn("Opening the billing portal from account deletion failed (#{error.class.name})")
    problem(PORTAL_FAILED, :bad_gateway)
  end

  private

  # A refusal the Mac tells apart by its code. On the web, a running
  # or pending subscription refuses on the deletion page, which then offers
  # the portal and shows its own, shorter text (web:) beside the button.
  def refuse(message, code, status, portal: false, web: message)
    return render(json: { error: message, code: code }, status: status) if native_request?
    return problem(message, status) unless portal

    @user = current_session.user
    @refusal = web
    render :new, status: status
  end
end
