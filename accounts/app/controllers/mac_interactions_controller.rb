# FR-225. Keep uploads out of Rails' automatic body parsing and parameter
# logging. Only the bounded reader in this action reads the body.
class MacInteractionsController < ActionController::Metal
  RATE_SCOPE = "mac-interactions".freeze
  RATE_LIMIT = 360

  def create
    request.request_parameters = {}
    response.set_header("Cache-Control", "no-store")
    return reply(403) if request.has_header?("HTTP_ORIGIN") || request.has_header?("HTTP_SEC_FETCH_SITE")
    return reply(415) unless request.media_type == "application/json"

    session = UserSession.lookup_native_authorization(request.authorization)
    return reply(401) unless session
    unless RequestLimit.allowed?(RATE_SCOPE, session.user_id, RATE_LIMIT)
      response.set_header("Retry-After", RequestLimit.retry_after(RATE_SCOPE, session.user_id).to_s)
      return reply(429)
    end

    # ActionDispatch's content_length reads the entire body on chunked requests.
    return reply(413) if request.get_header("CONTENT_LENGTH").to_i > MacInteractionBatch::MAX_BYTES

    body = request.body&.read(MacInteractionBatch::MAX_BYTES + 1).to_s
    rows = MacInteractionBatch.decode(body)
    MacInteraction.store(session.user_id, rows)
    reply(204)
  rescue MacInteractionBatch::TooLarge
    reply(413)
  rescue MacInteractionBatch::Invalid
    reply(400)
  rescue ActiveRecord::InvalidForeignKey
    # The account may have been deleted since session lookup.
    reply(401)
  end

  private

  def reply(code)
    self.status = code
    self.response_body = ""
  end
end
