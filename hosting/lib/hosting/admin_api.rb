module Hosting
  # The admin API the account service calls with its AWS roles (HA-19,
  # HA-23, HA-24; hosting-api.md, "Account service calls"). The function
  # URL's IAM authentication and resource policy admit only the two roles;
  # this class answers each call only to the role named for it.
  class AdminApi
    WEB = :web
    WORKER = :worker
    AWAKE_SECONDS = 15 * 60
    # Count accounts' live apps: at most this many accounts in one call,
    # counted this many at a time, all within this many seconds, well under
    # the account service's 5 second read timeout.
    MAX_COUNTED_ACCOUNTS = 100
    COUNT_WORKERS = 10
    COUNT_SECONDS = 2.0

    # clock: monotonic seconds, for the count's deadline.
    def initialize(deps, count_seconds: COUNT_SECONDS, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @deps = deps
      @store = deps.store
      @count_seconds = count_seconds
      @clock = clock
    end

    def call(request)
      route(request, role_of(request.caller_arn)).tap { |response| response.headers["cache-control"] = "no-store" }
    rescue Error => e
      Http.error(e)
    rescue StandardError => e
      @deps.log.call({ "event" => "admin_error", "error" => e.class.name })
      Http.error(Error.new(500, "internal"))
    end

    # An assumed-role ARN, arn:aws:sts::<account>:assumed-role/<name>/<session>,
    # matched against the configured role ARN, arn:aws:iam::<account>:role/<name>.
    def role_of(caller_arn)
      raise Error.new(401, "unauthenticated") unless caller_arn.is_a?(String)
      match = %r{\Aarn:aws:sts::(\d{12}):assumed-role/([\w+=,.@-]+)/[\w+=,.@-]+\z}.match(caller_arn)
      raise Error.new(403, "forbidden") unless match
      { WEB => @deps.config.accounts_web_role_arn, WORKER => @deps.config.accounts_worker_role_arn }.each do |role, arn|
        return role if arn == "arn:aws:iam::#{match[1]}:role/#{match[2]}"
      end
      raise Error.new(403, "forbidden")
    end

    private

    def route(request, role)
      method, path = request.method, request.path
      case path
      when %r{\A/admin/v1/accounts/(.*)/apps\z}
        allow!(role, WEB, method, "GET")
        list_apps(Check.account_id(Regexp.last_match(1)))
      when "/admin/v1/app-counts"
        allow!(role, WEB, method, "POST")
        count_apps(Http.body!(request, %w[account_ids])["account_ids"])
      when %r{\A/admin/v1/apps/([^/]+)\z}
        # The worker reads the app before it delivers a deferred rename
        # again, to see whether a later rename superseded it (FR-206).
        allow!(role, [WEB, WORKER], method, "GET")
        read_app(Regexp.last_match(1))
      when %r{\A/admin/v1/hosts/([^/]+)\z}
        allow!(role, WEB, method, "GET")
        find_host(Regexp.last_match(1), include_retired: include_retired?(request))
      when %r{\A/admin/v1/apps/([^/]+)/make-private\z}
        allow!(role, WEB, method, "POST")
        Http.body!(request, [])
        make_private(Regexp.last_match(1))
      when %r{\A/admin/v1/apps/([^/]+)/allow-share\z}
        allow!(role, WEB, method, "POST")
        Http.body!(request, [])
        allow_share(Regexp.last_match(1))
      when %r{\A/admin/v1/apps/([^/]+)/rename\z}
        raise Error.new(404, "not_found") unless @deps.config.renames_enabled
        # The account service's web task sends an admin's rename, and its
        # worker delivers it again while the web task could not (FR-206).
        allow!(role, [WEB, WORKER], method, "POST")
        rename(Regexp.last_match(1), Http.body!(request, %w[prefix rename_id allow_brand]))
      when %r{\A/admin/v1/apps/([^/]+)/take-down\z}
        allow!(role, WEB, method, "POST")
        Http.body!(request, [])
        take_down(Regexp.last_match(1))
      when %r{\A/admin/v1/accounts/(.*)/state\z}
        allow!(role, WORKER, method, "PUT")
        set_state(Check.account_id(Regexp.last_match(1)), Http.body!(request, %w[state version]))
      when %r{\A/admin/v1/accounts/(.*)/teardown\z}
        allow!(role, WORKER, method, "POST")
        Http.body!(request, [])
        teardown(Check.account_id(Regexp.last_match(1)))
      else
        raise Error.new(404, "not_found")
      end
    end

    # wanted: the role, or the roles, that may make the call.
    def allow!(role, wanted, method, wanted_method)
      raise Error.new(404, "not_found") unless method == wanted_method
      raise Error.new(403, "forbidden") unless Array(wanted).include?(role)
    end

    # flagged_removed: a removed app that still carries an admin's Make
    # private is found too, since it still holds its account.
    def app!(app_id, flagged_removed: false)
      app = Ids::APP_ID.match?(app_id) && @store.app(app_id)
      raise Error.new(404, "not_found") unless app && (app["state"] != "removed" || (flagged_removed && flagged?(app)))
      app
    end

    def flagged?(app)
      app["admin_private"] == true
    end

    def list_apps(account_id)
      account = @store.account(account_id)
      held = account["admin_hold"] == true
      # The index, read eventually consistent, only says which apps: each
      # is read again from the table, so one just removed is shown as it
      # now is, with no visitor figures, or not at all (HA-20).
      current = @store.apps_for_account(account_id).filter_map { |app| @store.app(app["app_id"]) }
      apps = current.reject { |app| app["state"] == "removed" && !flagged?(app) }.map do |app|
        figures = shown_figures(app)
        {
          "app_id" => app["app_id"], "name" => app["name"], "address" => @deps.config.address(app["name"]),
          "state" => app["state"], "shared" => app["shared"] == true, "admin_private" => admin_private?(app, held),
          "awake" => awake?(figures),
          "views_7d" => figures["views_7d"].to_i, "last_visit_at" => figures["last_visit_at"],
          "deployed_at" => app["deployed_at"]
        }
      end
      Http.json(200, { "account_id" => account_id, "account_state" => account["state"], "apps" => apps })
    end

    # The users list's count per account, for a page of accounts in one
    # call (AD-4): each account's apps in the live state, counted side by
    # side when asked. An account not counted by the deadline, or whose
    # count failed, is left out.
    def count_apps(account_ids)
      Check.bad("account_ids") unless account_ids.is_a?(Array) && (1..MAX_COUNTED_ACCOUNTS).cover?(account_ids.length)
      ids = account_ids.map { |account_id| Check.pattern(account_id, Check::ACCOUNT_ID, "account_ids") }.uniq
      Http.json(200, { "live_apps" => live_counts(ids) })
    end

    # One deadline for the whole call: no count starts after it, a worker
    # still counting at it is stopped, and a count that comes back after it
    # is not given. Each miss is logged.
    def live_counts(ids)
      deadline = @clock.call + @count_seconds
      pending = Queue.new
      ids.each { |account_id| pending << account_id }
      pending.close
      counts = {}
      failed = []
      lock = Mutex.new
      closed = false
      workers = Array.new([COUNT_WORKERS, ids.length].min) do
        Thread.new do
          Thread.current.report_on_exception = false
          while (account_id = pending.pop)
            left = deadline - @clock.call
            break unless left.positive?

            count = count_one(account_id, left)
            on_time = @clock.call <= deadline
            lock.synchronize do
              if count == :failed then failed << account_id
              elsif count && on_time && !closed then counts[account_id] = count
              end
            end
          end
        end
      end
      workers.each { |worker| worker.join([deadline - @clock.call, 0].max) }
      lock.synchronize { closed = true }
      workers.each(&:kill).each(&:join)
      given, failed = lock.synchronize { [counts.dup, failed.dup] }
      ids.each do |account_id|
        next if given.key?(account_id) || failed.include?(account_id)

        @deps.log.call({ "event" => "live_count_late", "account_id" => account_id })
      end
      given
    end

    def count_one(account_id, left)
      @store.live_app_count(account_id, timeout: left)
    rescue StandardError => e
      @deps.log.call({ "event" => "live_count_failed", "account_id" => account_id, "error" => e.class.name })
      :failed
    end

    # A removed app shows no visitor figures (HA-20), whatever its record
    # holds: a removal by an earlier release left its summary in place.
    def shown_figures(app)
      app["state"] == "removed" ? {} : app["figures"] || {}
    end

    def awake?(figures)
      last = figures["last_visit_at"]
      !last.nil? && @deps.now - Time.iso8601(last) < AWAKE_SECONDS
    end

    def read_app(app_id)
      app = app!(app_id, flagged_removed: true)
      figures = shown_figures(app)
      # A removed app's days went with it (HA-20); an eventually
      # consistent read may still return some, so none is read.
      days = app["state"] == "removed" ? {} : @store.days(app_id).to_h { |item| [item["day"], item] }
      today = @deps.now.utc.to_date
      per_day = (0..13).map { |back| (today - 13 + back).iso8601 }.map { |day| { "date" => day, "views" => days.dig(day, "views").to_i } }
      Http.json(200, {
                  "app_id" => app_id, "account_id" => app["account_id"], "name" => app["name"],
                  "address" => @deps.config.address(app["name"]), "previous_names" => previous_names(app),
                  "state" => app["state"], "stack" => app["stack"],
                  "shared" => app["shared"] == true, "shared_at" => app["shared_at"],
                  "admin_private" => admin_private?(app, @store.admin_hold?(app["account_id"])),
                  "catalog_entry" => app["catalog_entry"],
                  "workspace_id" => app["workspace_id"], "task_id" => app["task_id"], "deployed_at" => app["deployed_at"],
                  "image_digest" => app["live_digest"], "image_size_bytes" => app["image_size_bytes"],
                  "database_name" => app["stack"] == "web_app" ? AppDatabase.login(app_id) : nil,
                  "database_size_bytes" => app["database_size_bytes"], "database_full" => app["database_full"] == true,
                  "figures" => {
                    "as_of" => figures["as_of"], "views_7d" => figures["views_7d"].to_i,
                    "views_all_time" => days.values.sum { |item| item["views"].to_i },
                    "visitors_7d" => figures["visitors_7d"].to_i, "wake_ups_7d" => figures["wake_ups_7d"].to_i,
                    "server_errors_7d" => figures["server_errors_7d"].to_i, "last_visit_at" => figures["last_visit_at"],
                    "views_per_day" => per_day
                  }
                })
    end

    # include_retired: for the admin page's search only, never the gate's
    # lookup: a name an app has left (HA-28) is found too, with the host
    # the app has now, so a report that names an old link still finds the
    # app. The gate never resolves one.
    def find_host(host, include_retired: false)
      suffix = ".#{@deps.config.apps_domain}"
      name = host.downcase.delete_suffix(suffix)
      entry = host.downcase.end_with?(suffix) && !name.include?(".") && @store.name(name)
      if include_retired && entry && entry["state"] == Store::RENAMED && (app = @store.app(entry["app_id"]))
        return Http.json(200, { "app_id" => entry["app_id"], "account_id" => entry["account_id"], "host" => host.downcase,
                                "state" => Store::RENAMED, "current_host" => "#{app["name"]}#{suffix}" })
      end
      raise Error.new(404, "not_found") unless entry && %w[reserved live].include?(entry["state"])
      Http.json(200, { "app_id" => entry["app_id"], "account_id" => entry["account_id"], "host" => host.downcase,
                       "state" => entry["state"] })
    end

    def include_retired?(request)
      case request.query["include_retired"]
      when nil, "false", "0" then false
      when "true", "1" then true
      else Check.bad("include_retired")
      end
    end

    # An admin's rename (HA-28, AD-19): any live app, whatever an admin's
    # Make private, with the prefix the admin typed. rename_id: the account
    # service's ID of this rename, which makes a repeated one answer the
    # app as it is. allow_brand: true when the admin allows a part of the
    # prefix to start with a brand (Ids::BRANDS); absent is false.
    def rename(app_id, fields)
      rename_id = Check.uuid(fields, "rename_id")
      allow_brand = fields.key?("allow_brand") && Check.boolean(fields, "allow_brand")
      prefix = Check.rename_prefix(fields["prefix"], allow_brand: allow_brand)
      app = Renaming.new(@deps).admin(app!(app_id), prefix, rename_id, allow_brand: allow_brand)
      left = (app[Store::PREVIOUS_NAMES] || []).last
      Http.json(200, { "app_id" => app_id, "name" => app["name"], "address" => @deps.config.address(app["name"]),
                       "previous_name" => left && left["name"] })
    end

    # The app's earlier names, oldest first (HA-28).
    def previous_names(app)
      (app[Store::PREVIOUS_NAMES] || []).map do |left|
        { "name" => left["name"], "address" => @deps.config.address(left["name"]), "renamed_at" => left["renamed_at"],
          "renamed_by" => left["renamed_by"] }
      end
    end

    # Share off and a new gate generation, which ends every cookie (HA-15).
    # The admin's flag is set on the name entry and the app, which the
    # owner's Share checks in its own conditional writes, so a Make private
    # that lands while Share runs wins; and the account is held, so no app
    # of it, a new one included, may be shared until an admin allows it
    # (409 admin_private, AD-7).
    #
    # The app and its name entry are written together, only while the app
    # still has the name read (Store#write_app_and_name): a rename that
    # lands in between (HA-28) refuses the write, and the app is read again,
    # so the flag reaches the name the app now has, never the one it left.
    def make_private(app_id)
      entry = with_current_name(app_id) do |app|
        @store.write_app_and_name(app, name_set: { "shared" => false, "admin_private" => true }, name_add: { "gate_generation" => 1 },
                                       app_set: { "shared" => false, "shared_at" => nil, "admin_private" => true })
      end
      @store.set_admin_hold(@store.app(app_id)["account_id"], true)
      Http.json(200, { "app_id" => app_id, "shared" => false, "admin_private" => true,
                       "gate_generation" => entry["gate_generation"] })
    end

    # Reads of the app, each followed by one write of it and its name
    # entry, before the call is answered unavailable.
    NAME_WRITE_TRIES = 3

    # Yields the app as read, again after a write refused because the app
    # was renamed (or its name entry changed) meanwhile.
    def with_current_name(app_id, flagged_removed: false)
      NAME_WRITE_TRIES.times do
        return yield app!(app_id, flagged_removed: flagged_removed)
      rescue ConditionFailed, Busy
        next
      end
      raise Error.new(503, "unavailable", "the app kept changing", headers: { "retry-after" => "1" })
    end

    # Clears an admin's Make private of the app, and the account's hold
    # once no app of the account, a removed one included, still carries its
    # own flag; so each app an admin made private is allowed on its own. A
    # removed app that still carries the flag can be allowed too. Share
    # itself stays off until the owner turns it on.
    #
    # Make private sets the app's flag before the hold, so a hold cleared
    # here while another Make private runs is set again: either the check
    # after the clear sees that app's flag, or its hold lands after the
    # clear.
    def allow_share(app_id)
      app = with_current_name(app_id, flagged_removed: true) do |read|
        @store.write_app_and_name(read, name_set: { "admin_private" => false }, app_set: { "admin_private" => false })
        read
      end
      account_id = app["account_id"]
      held = flagged_app?(account_id)
      unless held
        @store.set_admin_hold(account_id, false)
        held = flagged_app?(account_id)
        @store.set_admin_hold(account_id, true) if held
      end
      Http.json(200, { "app_id" => app_id, "admin_private" => false, "account_held" => held })
    end

    # The by-account index is eventually consistent, so it only names the
    # account's apps; each is then read with a consistent read, so a stale
    # flag in the index neither keeps nor drops the hold. An app made so
    # recently that the index does not list it yet is not seen: a Make
    # private of it racing this Allow share could leave the account
    # unheld, though that app's own flag still refuses its Share.
    def flagged_app?(account_id)
      @store.apps_for_account(account_id).any? { |item| (app = @store.app(item["app_id"])) && flagged?(app) }
    end

    # The app's own flag or its account's hold.
    def admin_private?(app, held)
      app["admin_private"] == true || held
    end

    def take_down(app_id)
      app = Ids::APP_ID.match?(app_id) && @store.app(app_id)
      raise Error.new(404, "not_found") unless app
      app = Remover.new(@deps).start(app)
      Http.json(app["state"] == "removed" ? 200 : 202, { "app_id" => app_id, "state" => app["state"] })
    end

    # Lock and Unlock (HA-23, FR-184, FR-098). A disabled account's apps lose
    # Share and every gate cookie.
    def set_state(account_id, fields)
      state = fields["state"]
      Check.bad("state") unless %w[active disabled].include?(state)
      version = fields["version"]
      Check.bad("version") unless version.is_a?(Integer) && version.positive?
      account = @store.set_account_state(account_id, state, version)
      applied = account["state_version"] == version && account["state"] == state
      # Every name the account's apps have now, from the names' index and
      # from the apps' records, which a rename just before cannot hide
      # (Store#account_names); never a name an app has left (HA-28).
      @store.account_names(account_id).each do |name, app_id|
        set = { "account_state" => account["state"] }
        add = {}
        if applied && state == "disabled"
          set["shared"] = false
          add["gate_generation"] = 1
        end
        written = @store.write_account_name(name, set: set, add: add)
        @store.update_app(app_id, set: { "shared" => false, "shared_at" => nil }) if written && set.key?("shared")
      end
      Http.json(200, { "account_id" => account_id, "state" => account["state"], "version" => account["state_version"] })
    end

    def teardown(account_id)
      progress = Teardown.new(@deps).mark(account_id)
      Http.json(progress["apps_left"].zero? ? 200 : 202, progress)
    end
  end
end

require "date"
