# POST /hosting_tokens: the Mac exchanges its native session for a hosting
# token, which it sends to the hosting service in place of the session
# (hosting-api.md, "Mac calls"; FR-188). A locked or unverified account
# still gets one: the hosting service reports either, and a locked
# account's own token may still read its deploys there. Without a usable
# signing key it answers 503 (HostingToken).
class HostingTokensController < ActionController::API
  before_action { response.set_header("Cache-Control", "no-store") }

  def create
    match = /\ABearer ([A-Za-z0-9_-]{43})\z/i.match(request.authorization.to_s)
    user_session = match && UserSession.lookup(match[1], "native", require_usable: false)
    return render(json: { error: "A valid Leverage credential is required." }, status: :unauthorized) unless user_session

    minted = HostingToken.mint(user_session)
    render json: { token: minted.token, audience: HostingToken::AUDIENCE, expires_at: minted.expires_at.utc.iso8601 },
      status: :created
  rescue HostingToken::Unavailable => error
    render json: { error: error.message }, status: :service_unavailable
  end
end
