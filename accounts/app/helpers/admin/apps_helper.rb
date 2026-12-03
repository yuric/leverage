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
    # its own. nil when the address is not of the apps domain.
    def admin_app_open_path(app)
      address = admin_app_address(app)
      # host is a routing option of its own, so the query is built here.
      address && "#{hosting_gate_path}?#{{ host: URI(address).host, return: "/" }.to_query}"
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
