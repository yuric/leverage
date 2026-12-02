# The account service's part of the gate (FR-182, HA-14; hosting-api.md, "The
# gate"). The router sends a visitor without a gate cookie here; a signed-in
# account that owns the app, or an admin, goes back to the app's host with a
# one-time code the router redeems server to server.
class HostingGatesController < ApplicationController
  # GET /hosting/gate?host=<host>&return=<path>
  def show
    return head :not_acceptable if native_request?

    host = Hosting.app_host(params[:host])
    return refuse("This address is not a Leverage app.", :bad_request) unless host

    path = Hosting.return_path(params[:return])
    user_session = current_session
    unless user_session
      # Sign-in comes back here (SessionsController#create).
      session[:gate] = { "host" => host, "return" => path }
      return redirect_to new_session_path
    end

    admin = Hosting::Admin.client
    return unavailable unless admin

    app = admin.host(host)
    return refuse("There is no app at this address.", :not_found) unless app && app["host"] == host

    user = user_session.user
    role = if app["account_id"] == user.hosting_account_id then "owner" elsif user.admin? then "admin" end
    return refuse("This app is private. Only its owner can open it.", :forbidden) unless role

    if role == "admin"
      # Every admin open of an app is recorded (FR-103), before the code.
      owner = User.find_by(id: app["account_id"]) if Hosting::ACCOUNT_ID.match?(app["account_id"].to_s)
      AdminChange.authorized(user_session) { |actor| AdminChange.record!(actor, owner, "open_app") }
    end
    code = GateCode.issue(user, host, role)
    redirect_to "https://#{host}/.leverage/gate?#{{ code: code, return: path }.to_query}", allow_other_host: true
  rescue Hosting::Unavailable
    unavailable
  rescue AdminChange::Forbidden
    refuse("This app is private. Only its owner can open it.", :forbidden)
  end

  private

  def unavailable
    response.set_header("Retry-After", "5")
    refuse("Leverage can’t open this app right now. Try again in a moment.", :service_unavailable)
  end

  def refuse(message, status)
    render :refused, locals: { message: message }, status: status
  end
end
