module Admin
  # Figures from the hosting service's admin API, as the admin page shows
  # them (FR-092, FR-093). Values the API has not read yet show as "Not yet".
  module AppsHelper
    # What each refusal of a rename tells the admin (hosting-api.md,
    # "Rename an app").
    RENAME_REFUSALS = {
      "invalid_name" => "That prefix can’t be used. Use 1 to 42 lowercase letters, digits and single hyphens, " \
        "starting and ending with a letter or digit, without Leverage’s name, a sign-in word as a part, " \
        "or, unless you allow it, a part that starts with a brand.",
      "rename_limit_reached" => "This app has been renamed 20 times, the most an app can be.",
      "rename_mismatch" => "This rename was already sent with another prefix. Open Rename again to start a new one.",
      "account_locked" => "The owner’s account is locked. Unlock it before renaming its apps.",
      "account_deleted" => "The owner’s account is being deleted, so its apps can’t be renamed.",
      "app_not_live" => "Only a live app can be renamed.",
      "app_removed" => "The app is being taken down, so it can’t be renamed.",
      "not_found" => "The hosting service has no such app, or renaming is off there."
    }.freeze

    # What the app's admin page says of its last rename (FR-206), or nil for
    # none and for one done.
    def admin_rename_status(rename)
      return unless rename

      case rename.state
      when "pending"
        error = " The hosting service last answered #{rename.last_error}." if rename.last_error
        "A rename to #{rename.target} is waiting to be sent (#{pluralize(rename.attempts, "try")} so far).#{error}"
      when "refused"
        "Rename to #{rename.target} was refused: #{RENAME_REFUSALS.fetch(rename.outcome.to_s, rename.outcome)}"
      when "superseded" then "Rename to #{rename.target} was not sent: the app was renamed to #{rename.outcome} meanwhile."
      when "gave_up"
        "Rename to #{rename.target} was given up after #{HostingRename::GIVE_UP_AFTER.inspect} without an answer" \
          "#{" (last: #{rename.last_error})" if rename.last_error}."
      end
    end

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
