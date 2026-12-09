class AccountsController < ApplicationController
  def show
    return head :not_acceptable if native_request?
    @user = current_session&.user
    return redirect_to new_session_path unless @user

    @public_download_enabled = public_download_enabled?
  end

  private

  def public_download_enabled?
    ENV["LEVERAGE_PUBLIC_DOWNLOAD_ENABLED"] == "true"
  end
end
