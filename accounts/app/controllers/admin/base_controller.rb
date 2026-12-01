module Admin
  class BaseController < ApplicationController
    layout "admin"
    POLICY = "default-src 'none'; style-src 'self'; script-src 'self'; img-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'".freeze

    prepend_before_action :admin_access
    helper_method :current_admin
    rescue_from AdminChange::Forbidden do |error|
      problem(error.message, :forbidden)
    end
    rescue_from ActionController::InvalidAuthenticityToken do
      head :unprocessable_entity
    end
    rescue_from ActiveRecord::RecordNotFound do
      head :not_found
    end

    def not_found
      head :not_found
    end

    private

    def admin_access
      response.set_header("Content-Security-Policy", POLICY)
      response.set_header("Referrer-Policy", "same-origin")
      prevent_caching
      return head :not_acceptable if request.authorization.present? || request.format.json? || native_request?

      @admin_session = UserSession.lookup(session[:credential], "browser", require_usable: false)
      return redirect_to new_session_path unless @admin_session
      head :forbidden unless current_admin.usable? && current_admin.admin?
    end

    def current_admin = @admin_session.user
  end
end
