# The limits on wrong passwords, for sign-in and account deletion's password
# check (FR-051, ADR 0050). Every attempt draws on its client address's
# allowance. An attempt that carries no valid device token for the account
# also draws on the account's allowance, keyed by its normalized email
# address, so an address with no account is limited the same way. Only
# failures use either allowance. A refusal by either limit reads the same.
module PasswordLimits
  ADDRESS_SCOPE = "sign-in/failures".freeze
  ACCOUNT_SCOPE = "sign-in/account-failures".freeze
  FAILURES = 10
  # The browser's device token; __Host- in production, as the session's is.
  COOKIE = (Rails.env.production? ? "__Host-leverage_device" : "_leverage_device").freeze

  private

  # Runs the password check under both counters' locks and answers whether
  # the request may go on; on a refusal it has answered 429. The block
  # answers whether the password was right.
  def limit_password_attempt(email_address, device_token)
    account = User.normalize_value_for(:email_address, email_address.to_s)
    exempt = DeviceToken.valid_for?(device_token, account)
    account_refused = false
    allowed = RequestLimit.allowed?(ADDRESS_SCOPE, request.remote_ip, FAILURES) do
      next yield if exempt

      right = false
      account_refused = !RequestLimit.allowed?(ACCOUNT_SCOPE, account, FAILURES) { right = yield }
      # When the account's limit already refused the attempt, no password
      # check ran; return the address reservation so account-limit refusals
      # cannot use up the client address's allowance.
      right || account_refused
    end
    return true if allowed && !account_refused

    response.set_header("Retry-After", RequestLimit::WINDOW.to_i.to_s)
    problem("Too many requests. Try again in 15 minutes.", :too_many_requests)
    false
  end

  # The device token this request carries: the cookie in the browser, the
  # scope's device_token field in a native request, which never reads a
  # browser credential.
  def presented_device_token(scope)
    native_request? ? params.dig(scope, :device_token) : cookies.encrypted[COOKIE]
  end

  # Gives the client a fresh device token. Answers it for a native reply;
  # in the browser it is set as a cookie and nil is answered.
  def issue_device_token(user)
    token = DeviceToken.issue(user)
    return token if native_request?

    cookies.encrypted[COOKIE] = { value: token, expires: DeviceToken::LIFETIME.from_now, httponly: true,
      secure: Rails.env.production?, same_site: :lax }
    nil
  end
end
