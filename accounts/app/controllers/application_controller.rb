class ApplicationController < ActionController::Base
  protect_from_forgery with: :exception, unless: :native_request?
  before_action :prevent_caching
  rescue_from ActiveRecord::RecordInvalid do |error|
    problem(error.record.errors.full_messages.to_sentence)
  end
  rescue_from ActionController::ParameterMissing do
    problem("Enter the requested account details.", :bad_request)
  end

  private

  def account_fields(scope, *names)
    input = params.expect(scope => names)
    names.each do |name|
      value = input[name]
      raise ActionController::ParameterMissing, name unless value.is_a?(String) && value.present?
    end
    input
  end

  def finish(message)
    if native_request?
      notice(message, status: :ok)
    else
      redirect_to new_session_path, notice: message, status: :see_other
    end
  end

  def prevent_caching
    response.set_header("Cache-Control", "no-store")
  end

  # Native calls never read or write a browser credential, including when
  # callers also supply a cookie. A form POST always requires Rails' CSRF token.
  def native_request?
    request.media_type == "application/json" ||
      ((request.get? || request.delete?) && (request.format.json? || request.authorization.present?))
  end

  def current_session
    @current_session ||= if native_request?
      match = /\ABearer ([A-Za-z0-9_-]{43})\z/i.match(request.authorization.to_s)
      UserSession.lookup(match && match[1], "native")
    else
      UserSession.lookup(session[:credential], "browser")
    end
  end

  def throttle(scope, maximum, &attempt)
    return true if RequestLimit.allowed?(scope, request.remote_ip, maximum, &attempt)

    response.set_header("Retry-After", RequestLimit::WINDOW.to_i.to_s)
    problem("Too many requests. Try again in 15 minutes.", :too_many_requests)
    false
  end

  # A password check on the email, inside the "sign-in/failures" throttle's
  # block. The account's backoff (SignInLimit) comes first: an attempt it
  # refuses never reaches the password and counts as no failure for the
  # address. Answers what the check answered, or true when refused, which
  # the caller then answers with refuse_account_attempt.
  def account_attempt(email)
    @account_wait = SignInLimit.attempt(email, request.remote_ip)
    return true if @account_wait

    passed = yield
    SignInLimit.passed(email, request.remote_ip) if passed
    passed
  end

  def refuse_account_attempt
    return false unless @account_wait

    response.set_header("Retry-After", @account_wait.to_s)
    problem("Too many sign-in attempts. Try again in a minute.", :too_many_requests)
    true
  end

  def notice(message, status: :accepted)
    if native_request?
      render json: { message: message }, status: status
    else
      render "shared/message", locals: { message: message }, status: status
    end
  end

  def problem(message, status = :unprocessable_entity)
    if native_request?
      render json: { error: message }, status: status
    else
      render "shared/message", locals: { message: message }, status: status
    end
  end
end
