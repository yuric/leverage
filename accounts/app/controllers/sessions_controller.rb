class SessionsController < ApplicationController
  include PasswordLimits

  # A visit to a private app (HostingGatesController) arrives as a signed
  # gate parameter, which the form carries back.
  def new
    @gate = params[:gate] if GateVisit.read(params[:gate])
  end

  def create
    visit = GateVisit.read(params[:gate])
    @gate = params[:gate] if visit
    input = account_fields(:session, :email_address, :password)
    kind = native_request? ? "native" : "browser"
    user = token = nil
    allowed = limit_password_attempt(input[:email_address], presented_device_token(:session)) do
      user, token = UserSession.sign_in(input[:email_address], input[:password], kind)
      user.present?
    end
    return unless allowed
    return problem("Check your email and password, and verify your email before signing in.", :unauthorized) unless user

    device_token = issue_device_token(user)
    if native_request?
      render json: { token: token, user: user.public_identity, device_token: device_token }, status: :created
    else
      current_session&.destroy!
      reset_session
      session[:credential] = token
      # A visit to a private app accepted within 5 minutes goes on to the gate,
      # which checks it again. The page's form-action stays 'self' and a browser
      # that enforces it checks every redirect of the POST, so the POST is
      # answered with this service's own page, which then starts a new
      # navigation to the gate (a refresh, with a link for a browser that does
      # not follow it). The cutoff is the time of sign-in.
      if visit
        @gate_path = hosting_gate_path(params: { host: visit["host"], return: visit["return"] })
        return render :continue
      end
      redirect_to account_path, status: :see_other
    end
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
