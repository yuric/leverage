module Admin
  # Apps, read and changed through the hosting service's admin API with the
  # web task's role (FR-093, FR-183). Every change is recorded before the
  # instruction is sent (FR-103).
  class AppsController < BaseController
    UNAVAILABLE = "Leverage couldn’t reach the hosting service. Try again in a moment.".freeze

    before_action :admin_api
    before_action :find_app, only: %i[show confirm_allow_share confirm_take_down]
    rescue_from Hosting::Unavailable do
      problem(UNAVAILABLE, :service_unavailable)
    end

    # GET /admin/apps, and ?host= to find an app by its address.
    def index
      @query = params[:host].to_s.strip
      return if @query.empty?

      app = @admin_api.host(host_of(@query))
      return redirect_to admin_app_path(app["app_id"]) if app && Hosting::APP_ID.match?(app["app_id"].to_s)

      flash.now[:alert] = "No app has the address #{@query}."
      render :index, status: :not_found
    end

    def show
    end

    def confirm_take_down
    end

    def make_private
      app_id = params[:id]
      return head :not_found unless record("make_private", app_id) && @admin_api.make_private(app_id)

      redirect_to admin_app_path(app_id), notice: "Made the app private. Earlier gate cookies stop working within a minute.",
        status: :see_other
    end

    def confirm_allow_share
    end

    # Clears an admin's Make private, so the owner may turn Share on again
    # (AD-7; hosting-api.md, "Allow Share again").
    def allow_share
      app_id = params[:id]
      unless request.request_parameters["confirmed"] == "1"
        return problem("Confirm that you want to let the owner share this app again.")
      end
      return head :not_found unless record("allow_share", app_id) && @admin_api.allow_share(app_id)

      redirect_to admin_app_path(app_id), notice: "The owner can share the app again. It stays private until they do.",
        status: :see_other
    end

    def take_down
      app_id = params[:id]
      unless request.request_parameters["confirmed"] == "1"
        return problem("Confirm that you want to take this app down.")
      end

      result = record("take_down", app_id) && @admin_api.take_down(app_id)
      return head :not_found unless result

      # A removed app has no page left (hosting-api.md, "Read an app").
      return redirect_to admin_apps_path, notice: "Took the app down.", status: :see_other if result["state"] == "removed"

      redirect_to admin_app_path(app_id), notice: "Taking the app down.", status: :see_other
    end

    private

    def admin_api
      @admin_api = Hosting::Admin.client
      problem("Hosted apps are not set up on this service.", :service_unavailable) unless @admin_api
    end

    def find_app
      @app = @admin_api.app(params[:id])
      return head :not_found unless @app

      @owner = User.find_by(id: @app["account_id"]) if Hosting::ACCOUNT_ID.match?(@app["account_id"].to_s)
    end

    # Records the change, naming the app's owner read from the app itself;
    # false for an unknown app, which is left unrecorded.
    def record(field, app_id)
      app = @admin_api.app(app_id)
      return false unless app

      owner = User.find_by(id: app["account_id"]) if Hosting::ACCOUNT_ID.match?(app["account_id"].to_s)
      AdminChange.authorized(@admin_session) { |actor| AdminChange.record!(actor, owner, field) }
      true
    end

    # An address as an admin pastes it: a host, or a URL with a path.
    def host_of(query)
      URI(query.include?("://") ? query : "https://#{query}").host.to_s
    rescue URI::InvalidURIError
      ""
    end
  end
end
