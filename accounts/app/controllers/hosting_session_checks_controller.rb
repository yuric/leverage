# POST /hosting/v1/sessions/check (hosting-api.md, "Check a hosted
# session"), with HostingCallsController's identity check: whether a token
# is a live hosting token, and for which account. Only a hosting token
# (HostingToken) is accepted; a native session's own token is not, so the
# hosting service never needs the Mac's session.
class HostingSessionChecksController < HostingCallsController
  def check_session
    user_session = HostingToken.session_for(fields("session")["session"])
    return error(:not_found, "session_invalid", "The token is not a live hosting token.") unless user_session

    user = user_session.user
    render json: { account_id: user.hosting_account_id, verified: user.verified_at?, locked: user.disabled_at? }
  end
end
