class SessionsController < ApplicationController
  # A visit to a private app in the last 5 minutes (create, below) ends this
  # form's POST in a redirect to the app's host, which form-action must allow.
  def new
    gate = HostingGatesController.pending_visit(session[:gate])
    allow_form_redirect_to(gate["host"]) if gate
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
      gate = HostingGatesController.pending_visit(session[:gate])
      current_session&.destroy!
      reset_session
      session[:credential] = token
      # A visit to a private app in the last 5 minutes returns to the gate,
      # which checks it again.
      if gate
        return redirect_to hosting_gate_path(params: { host: gate["host"], return: gate["return"] }), status: :see_other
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
