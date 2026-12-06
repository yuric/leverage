class AccountDeletionsController < ApplicationController
  CONFIRMATION = "delete".freeze

  def new
    return head :not_acceptable if native_request?
    @user = current_session&.user
    redirect_to new_session_path unless @user
  end

  # A session alone cannot delete the account: the request also carries the
  # current password and an explicit confirmation. Wrong passwords share the
  # sign-in failure allowance, so a stolen session cannot guess faster.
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
    return unless throttle("sign-in/failures", 10) { digest = User.confirm_password(user_session.user, password) }
    outcome = digest && User.delete_confirmed(user_session, digest)
    return problem("Check your password.", :forbidden) unless outcome
    if outcome == :last_admin
      return refuse("You are the only admin. Make another account an admin before deleting yours.", "last_admin", :forbidden)
    end
    return refuse(User::SUBSCRIPTION_RUNNING, "subscription_running", :conflict) if outcome == :subscription_running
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
    # The Mac shows its own message for billing_unavailable, as the PRD
    # asks of a checkout Stripe could not close.
    if outcome == :checkout_elsewhere
      until_closed = Billing::Checkout.sandbox_open_until(user_session.user)
      response.set_header("Retry-After", [until_closed.to_i - Time.current.to_i, 60].max.to_s)
      return refuse(User::CHECKOUT_ELSEWHERE, "billing_unavailable", :service_unavailable)
    end

    # The log names no account: the deleted address is not kept for auditing.
    Rails.logger.info("Account deleted on request of its owner")
    if native_request?
      head :no_content
    else
      reset_session
      redirect_to new_session_path, notice: "Your Leverage account is deleted. A confirmation is on its way to your email.",
        status: :see_other
    end
  end

  private

  # A refusal the Mac tells apart by its code.
  def refuse(message, code, status)
    return render(json: { error: message, code: code }, status: status) if native_request?

    problem(message, status)
  end
end
