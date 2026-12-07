module Admin
  # Apps, read and changed through the hosting service's admin API with the
  # web task's role (FR-093, FR-183). Every change is recorded before the
  # instruction is sent (FR-103).
  class AppsController < BaseController
    UNAVAILABLE = "Leverage couldn’t reach the hosting service. Try again in a moment.".freeze
    before_action :admin_api
    before_action :renames_enabled, only: %i[confirm_rename rename]
    before_action :find_app, only: %i[show confirm_allow_share confirm_take_down confirm_rename rename]
    rescue_from Hosting::Unavailable do
      problem(UNAVAILABLE, :service_unavailable)
    end

    # GET /admin/apps, and ?host= to find an app by its address.
    def index
      @query = params[:host].to_s.strip
      return if @query.empty?

      app = @admin_api.host(host_of(@query), include_retired: true)
      if app && Hosting::APP_ID.match?(app["app_id"].to_s)
        # An address the app has left (AD-19): its page, saying where it went.
        if app["state"] == "renamed"
          return redirect_to admin_app_path(app["app_id"]),
            notice: "#{app["host"]} was renamed. The app is now at #{app["current_host"]}."
        end
        return redirect_to admin_app_path(app["app_id"])
      end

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

    # The confirmation, prefilled with the current prefix and carrying a
    # rename ID of its own, so a repeated submission renames once (AD-19).
    # It shows a rename still waiting, which another may not replace.
    def confirm_rename
      return head :not_found unless @app["state"] == "live"

      @prefix = params[:prefix].presence || @app["name"].to_s.sub(/-[a-z0-9]{4,11}\z/, "")
      @rename_id = SecureRandom.uuid
    end

    # Recorded first (FR-103), then tried at once; a busy app or an
    # unavailable service leaves it to the worker (HostingRename). One
    # rename of an app waits at a time.
    def rename
      app_id = params[:id]
      rename_id = request.request_parameters["rename_id"].to_s
      prefix = request.request_parameters["prefix"].to_s.strip
      # HA-28: the admin allows a part of the prefix to start with a brand.
      @allow_brand = request.request_parameters["allow_brand"] == "1"
      unless Hosting::ACCOUNT_ID.match?(rename_id) && prefix.present?
        return problem("Open Rename again and type the new name’s prefix.")
      end
      return refuse_rename(prefix, Admin::AppsHelper::RENAME_REFUSALS["invalid_name"]) if prefix.length > HostingRename::PREFIX_LIMIT

      kind, row = HostingRename.queue(app_id, prefix, rename_id, @app["name"], allow_brand: @allow_brand) { record_rename }
      return refuse_rename(prefix, "#{helpers.admin_rename_status(row)} Wait for it before asking for another.") if kind == :waiting

      outcome, detail = row.state == "pending" ? HostingRename.deliver_now(rename_id, @admin_api) : [row.state.to_sym, row.outcome]
      case outcome
      when :renamed, :done
        redirect_to admin_app_path(app_id), status: :see_other,
          notice: "Renamed the app to #{detail}. Its old address stops working within a minute."
      when :refused, :superseded, :gave_up
        refuse_rename(prefix, helpers.admin_rename_status(row.reload))
      else
        redirect_to admin_app_path(app_id), status: :see_other,
          notice: "The hosting service can’t rename the app right now. Leverage will keep trying."
      end
    end

    private

    def renames_enabled
      head :not_found unless Hosting.renames_enabled?
    end

    def refuse_rename(prefix, message)
      @rename = nil # The alert says it.
      @prefix = prefix
      @rename_id = SecureRandom.uuid
      flash.now[:alert] = message
      render :confirm_rename, status: :unprocessable_entity
    end

    # Records the rename, naming the app's owner as the app read names it,
    # and, when the admin allowed a brand (HA-28), that waiver as a change
    # of its own.
    def record_rename
      owner = User.find_by(id: @app["account_id"]) if Hosting::ACCOUNT_ID.match?(@app["account_id"].to_s)
      AdminChange.authorized(@admin_session) do |actor|
        AdminChange.record!(actor, owner, "rename")
        AdminChange.record!(actor, owner, "rename_allow_brand") if @allow_brand
      end
    end

    def admin_api
      @admin_api = Hosting::Admin.client
      problem("Hosted apps are not set up on this service.", :service_unavailable) unless @admin_api
    end

    def find_app
      @app = @admin_api.app(params[:id])
      return head :not_found unless @app

      @rename = HostingRename.find_by(app_id: @app["app_id"].to_s)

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
