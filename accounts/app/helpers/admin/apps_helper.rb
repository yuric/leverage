module Admin
  # Figures from the hosting service's admin API, as the admin page shows
  # them (FR-092, FR-093). Values the API has not read yet show as "Not yet".
  module AppsHelper
    def admin_app_time(value, missing = "Never")
      time = Time.iso8601(value.to_s)
      tag.time(time.utc.strftime("%b %-d, %Y, %H:%M UTC"), datetime: time.utc.iso8601)
    rescue ArgumentError
      missing
    end

    # A live app whose deploy time the hosting service does not know (it
    # was restored from an older deploy record) shows it as unknown.
    def admin_app_deployed(app)
      admin_app_time(app["deployed_at"], app["state"] == "live" ? "Unknown" : "Not deployed")
    end

    def admin_app_bytes(value)
      value.is_a?(Integer) ? number_to_human_size(value) : "Not yet"
    end

    def admin_app_count(value)
      number_with_delimiter(value.to_i)
    end

    def admin_app_sharing(app)
      return "Shared" if app["shared"]

      app["admin_private"] ? "Made private by an admin" : "Private"
    end

    # Open on an account's apps: the account service's gate for the app's
    # host, never the host itself, so the admin confirms and the open is
    # recorded (FR-182, FR-103) even when the host would admit the visit on
    # its own. The link carries the signed admin-page mark, so the admin's
    # own app is confirmed and recorded too (FR-093). nil for an app that is
    # not live, which has nothing to open, or an address not of the apps
    # domain.
    def admin_app_open_path(app)
      address = admin_app_address(app) if app["state"] == "live"
      return unless address

      host = URI(address).host
      # host is a routing option of its own, so the query is built here.
      "#{hosting_gate_path}?#{{ admin: Hosting::AdminOpen.token(host), host: host, return: "/" }.to_query}"
    end

    # Only an https address of the apps domain becomes a link.
    def admin_app_address(app)
      address = app["address"].to_s
      host = URI(address).host if address.start_with?("https://")
      Hosting.app_host(host) ? address : nil
    rescue URI::InvalidURIError
      nil
    end
  end
end
