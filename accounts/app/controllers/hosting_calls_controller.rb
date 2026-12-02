# The hosting service's calls to the account service (hosting-api.md, "Calls
# to the account service"; FR-182, FR-183). Each answers only a caller whose
# identity header proves the route's role of the hosting service's account.
class HostingCallsController < ActionController::API
  MAX_BODY = 16.kilobytes
  ROUTES = { check_session: :hosting, live_apps_limit: :hosting, redeem_gate_code: :router }.freeze

  class InvalidRequest < StandardError; end

  # The body is read only after the identity check, from the raw bytes the
  # digest covers.
  wrap_parameters false

  before_action { response.set_header("Cache-Control", "no-store") }
  before_action :authenticate
  rescue_from(InvalidRequest) { error(:bad_request, "invalid_request", "The request body is not the documented JSON object.") }

  # POST /hosting/v1/sessions/check: whether a token is a live native
  # session, without extending or recording it.
  def check_session
    token = fields("session")["session"]
    user_session = UserSession.lookup(token, "native", require_usable: false)
    return error(:not_found, "session_invalid", "The token is not a live native session.") unless user_session

    user = user_session.user
    render json: { account_id: user.hosting_account_id, verified: user.verified_at?, locked: user.disabled_at? }
  end

  # GET /hosting/v1/accounts/{account_id}/live-apps-limit (FR-102, HA-18).
  def live_apps_limit
    account_id = request.path_parameters[:account_id].to_s
    user = Hosting::ACCOUNT_ID.match?(account_id) && User.find_by(numeric_id: account_id.to_i)
    return error(:not_found, "not_found", "No such account.") unless user

    render json: { account_id: user.hosting_account_id, live_apps_limit: Setting.live_apps_per_account }
  end

  # POST /hosting/v1/gate-codes/redeem (FR-182, HA-14).
  def redeem_gate_code
    input = fields("code", "host")
    answer = GateCode.redeem(input["code"], input["host"])
    return error(:not_found, "code_invalid", "The code is not valid for this host.") unless answer

    render json: answer
  end

  private

  def authenticate
    length = request.content_length.to_i
    body = request.raw_post.to_s if length <= MAX_BODY
    return error(:content_too_large, "too_large", "The request body is over 16 KiB.") if body.nil? || body.bytesize > MAX_BODY

    Hosting::Identity.new.verify!(request.headers[Hosting::Identity::HEADER], route: ROUTES.fetch(action_name.to_sym),
      method: request.request_method, path: request.fullpath, body: body)
  rescue Hosting::Identity::Refused => refusal
    Rails.logger.info("Hosting call refused (#{refusal.message})")
    error(:unauthorized, "unauthenticated", "The caller's identity was not accepted.")
  rescue Hosting::Unavailable
    response.set_header("Retry-After", "5")
    error(:service_unavailable, "unavailable", "The caller's identity cannot be checked now.")
  end

  # The body's JSON object, with exactly these fields.
  def fields(*names)
    object = JSON.parse(request.raw_post)
    raise InvalidRequest unless object.is_a?(Hash) && object.keys.sort == names.sort
    object
  rescue JSON::ParserError
    raise InvalidRequest
  end

  def error(status, code, message)
    render json: { error: { code: code, message: message } }, status: status
  end
end
