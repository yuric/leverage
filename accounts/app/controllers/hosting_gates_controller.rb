# The account service's part of the gate (FR-182, HA-14; hosting-api.md, "The
# gate"). The router sends a visitor without a gate cookie here; a signed-in
# account that owns the app, or an admin, goes back to the app's host with a
# one-time code the router redeems server to server.
class HostingGatesController < ApplicationController
  # How long a visit waits for its sign-in (SessionsController#create).
  VISIT_WAIT = 5.minutes
  # The admin's confirmation page: the service's policy, with the app's
  # host added to form-action (application.rb).
  CONFIRM_POLICY = "default-src 'none'; style-src 'self'; form-action 'self' https://%<host>s; " \
                   "frame-ancestors 'none'; base-uri 'none'".freeze

  # Whether a visit remembered before sign-in is still the one to return to.
  def self.pending_visit(gate, now: Time.current)
    return unless gate.is_a?(Hash) && gate["host"].is_a?(String) && gate["return"].is_a?(String) && gate["at"].is_a?(Integer)
    return unless now.to_i - gate["at"] <= VISIT_WAIT.to_i

    gate.slice("host", "return")
  end

  # GET /hosting/gate?host=<host>&return=<path>. The owner goes on to the
  # app; an admin is asked to confirm first, since a GET can come from any
  # page and every admin open is recorded (FR-103).
  def show
    open_app(confirmed: false)
  end

  # POST /hosting/gate: the admin's confirmation, with the form's token.
  def create
    open_app(confirmed: true)
  end

  private

  def open_app(confirmed:)
    return head :not_acceptable if native_request?

    host = Hosting.app_host(params[:host])
    return refuse("This address is not a Leverage app.", :bad_request) unless host

    path = Hosting.return_path(params[:return])
    user_session = current_session
    unless user_session
      # Sign-in comes back here (SessionsController#create), within VISIT_WAIT.
      session[:gate] = { "host" => host, "return" => path, "at" => Time.current.to_i }
      return redirect_to new_session_path
    end

    admin = Hosting::Admin.client
    return unavailable unless admin

    app = admin.host(host)
    # Only a live app can be opened: the router answers 404 for any other
    # before it redeems a code, so none is issued and nothing is recorded.
    return refuse("There is no app at this address.", :not_found) unless app && app["host"] == host && app["state"] == "live"

    user = user_session.user
    own = app["account_id"] == user.hosting_account_id
    # Open on the admin page is always the admin's, own app included
    # (FR-093, FR-103); any other visit to one's own app is the owner's.
    from_admin_page = user.admin? && Hosting::AdminOpen.from_admin_page?(params[:admin], host)
    role = if from_admin_page then "admin" elsif own then "owner" elsif user.admin? then "admin" end
    return refuse("This app is private. Only its owner can open it.", :forbidden) unless role

    if role == "admin"
      unless confirmed
        # The form's POST is redirected to the app's host; the page's
        # form-action names that one host so the redirect is allowed.
        response.set_header("Content-Security-Policy", CONFIRM_POLICY % { host: host })
        return render :confirm, locals: { host: host, path: path, own: own, admin_mark: (params[:admin] if from_admin_page) }
      end

      # Every admin open of an app is recorded (FR-103), before the code,
      # with the owner ID the hosting service gives for the app, so an
      # owner's account deleted since the confirmation is still named.
      owner_id = app["account_id"].to_s
      return refuse("This app is private. Only its owner can open it.", :forbidden) unless Hosting::ACCOUNT_ID.match?(owner_id)

      AdminChange.authorized(user_session) { |actor| AdminChange.record_open!(actor, owner_id) }
    end
    code = GateCode.issue(user, host, role)
    redirect_to "https://#{host}/.leverage/gate?#{{ code: code, return: path }.to_query}", allow_other_host: true
  rescue Hosting::Unavailable
    unavailable
  rescue AdminChange::Forbidden
    refuse("This app is private. Only its owner can open it.", :forbidden)
  end

  def unavailable
    response.set_header("Retry-After", "5")
    refuse("Leverage can’t open this app right now. Try again in a moment.", :service_unavailable)
  end

  def refuse(message, status)
    render :refused, locals: { message: message }, status: status
  end
end
