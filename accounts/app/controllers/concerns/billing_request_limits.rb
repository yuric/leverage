# The per-account limits on requests that may reach Stripe, for every
# controller that makes one. The key is the account's id under the limit's
# scope (RequestLimit), so one owner's loop cannot spend the service's
# Stripe rate limit and no other account is held up by it.
module BillingRequestLimits
  # Checkout, the portal, plan changes, confirmations and account deletion.
  STRIPE_SCOPE = "billing/stripe".freeze
  STRIPE_LIMIT = 60

  private

  def billing_request_allowed?(scope, maximum, user)
    RequestLimit.allowed?(scope, user.id, maximum)
  end

  # Answers 429 with the time left in the account's window. The log names
  # the limit only, not the account or the address.
  def refuse_billing_request(scope, user)
    Rails.logger.warn("Billing request refused by its rate limit (#{scope})")
    response.set_header("Retry-After", RequestLimit.retry_after(scope, user.id).to_s)
    problem("Too many billing requests. Try again later.", :too_many_requests)
  end
end
