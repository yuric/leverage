class SessionsController < ApplicationController
  # A visit to a private app (HostingGatesController) arrives as a signed
  # gate parameter, which the form carries back.
  def new
    @gate = params[:gate] if GateVisit.read(params[:gate])
  end

  def create
    input = account_fields(:session, :email_address, :password)
    kind = native_request? ? "native" : "browser"
    user = token = nil
    allowed = throttle("sign-in/failures", 10) do
      user, token = UserSession.sign_in(input[:email_address], input[:password], kind)
      user.present?
    end
    return unless allowed
    return problem("Check your email and password, and verify your email before signing in.", :unauthorized) unless user

    if native_request?
      render json: { token: token, user: user.public_identity }, status: :created
    else
      gate = GateVisit.read(params[:gate])
      current_session&.destroy!
      reset_session
      session[:credential] = token
      # A visit to a private app in the last 5 minutes goes on to the gate,
      # which checks it again. The page's form-action stays 'self' and a browser
      # that enforces it checks every redirect of the POST, so the POST ends at
      # this service's own continuation page.
      return redirect_to session_continue_path(gate: params[:gate]), status: :see_other if gate
      redirect_to account_path, status: :see_other
    end
  end

  # GET /session/continue?gate=<visit>: the page that finishes the sign-in's
  # form submission, then starts a new navigation to the gate (a refresh, with
  # a link for a browser that does not follow it).
  def continue
    return redirect_to new_session_path unless current_session

    gate = GateVisit.read(params[:gate])
    return redirect_to account_path unless gate

    @gate_path = hosting_gate_path(params: { host: gate["host"], return: gate["return"] })
  end

  def show
    return redirect_to account_path unless native_request?
    validated_session = current_session&.renew_native
    return problem("Sign in to Leverage again.", :unauthorized) unless validated_session
    render json: { user: validated_session.user.public_identity }
  end

  def destroy
    if native_request?
      return problem("Sign in to Leverage again.", :unauthorized) unless current_session
      current_session.destroy!
      head :no_content
    else
      current_session&.destroy!
      reset_session
      redirect_to new_session_path, status: :see_other
    end
  end
end
