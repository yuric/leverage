module Admin
  class SettingsController < BaseController
    def show
      @limit = Setting.live_apps_per_account
    end

    def update
      @limit = params[:live_apps_per_account]
      Setting.set_live_apps_per_account!(@admin_session, @limit)
      redirect_to admin_settings_path, notice: "Saved settings.", status: :see_other
    rescue ActiveRecord::RecordInvalid
      @errors = { live_apps_per_account: "Enter a positive whole number." }
      render :show, status: :unprocessable_entity
    end
  end
end
