class AccountsController < ApplicationController
  def show
    return head :not_acceptable if native_request?
    @user = current_session&.user
    redirect_to new_session_path unless @user
  end
end
