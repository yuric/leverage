module Hosting
  # The control API the Mac helper calls with a hosting token the account
  # service minted from the owner's hosted session (hosting-api.md, "Mac
  # calls"; FR-177, FR-187, HA-8, HA-18, HA-23). Its function URL is public,
  # so each client (an IPv4 address, or an IPv6 address's /64) is limited,
  # a token's signature is checked before the account service is asked, a
  # signed token the account service called invalid is remembered for a
  # minute, and the receipt public keys are read from KMS once per
  # execution environment.
  class ControlApi
    GRANT_SECONDS = 15 * 60
    NAME_ATTEMPTS = 8
    BEARER = /\ABearer ([A-Za-z0-9_.-]{20,512})\z/
    # Seconds to wait before a call again while no token key is set.
    UNAVAILABLE_RETRY = "60".freeze
    # Seconds to wait before a Share again whose transaction met another.
    BUSY_RETRY = "1".freeze
    # How long a push grant's making of the repository may still land: the
    # control function's timeout (Control in service.yaml, which
    # infra/hosted-apps/test_templates.py compares with this) and a margin
    # for the clocks of two functions.
    REPOSITORY_USE_SECONDS = 90

    def initialize(deps, limiter: RateLimiter.new, invalid: RecentSet.new)
      @deps = deps
      @store = deps.store
      @limiter = limiter
      @invalid = invalid
      @public_keys = {}
      @token_keys = HostingToken.public_keys(deps.config.hosting_token_keys || [])
    end

    def call(request)
      wait = @limiter.wait_for(RateLimiter.client_key(request.source_ip), @deps.now)
      raise Error.new(429, "rate_limited", headers: { "retry-after" => wait.to_s }) if wait
      response = route(request)
      response.headers["cache-control"] = "no-store"
      response
    rescue Error => e
      Http.error(e)
    rescue StandardError => e
      @deps.log.call({ "event" => "control_error", "error" => e.class.name })
      Http.error(Error.new(500, "internal"))
    end

    private

    APP_PATH = %r{\A/v1/workspaces/([^/]+)/tasks/([^/]+)/app(/share|/remove|/name)?\z}

    def route(request)
      method, path = request.method, request.path
      return keys if method == "GET" && path == "/v1/keys"

      if method == "POST" && path == "/v1/push-grants"
        push_grant(request)
      elsif method == "POST" && path == "/v1/deploys"
        start_deploy(request)
      elsif method == "GET" && (match = %r{\A/v1/deploys/([^/]+)\z}.match(path))
        read_deploy(request, match[1])
      elsif (match = APP_PATH.match(path))
        app_call(request, method, match[1], match[2], match[3])
      else
        raise Error.new(404, "not_found")
      end
    end

    # --- Authentication ----------------------------------------------------

    # The hosting token: its signature, audience and expiry checked here
    # with the account service's public keys first, so a forged or random
    # bearer costs no call; then its session asked of the account service
    # on every call, never stored (hosting-api.md, "Mac calls"). A signed
    # token the account service called invalid is refused for the next
    # minute without asking again. Reads stay open to a locked account's own
    # token, so the helper can see a deploy end; changes are refused.
    def account_for!(request, read: false)
      # With no public key configured no token can be checked: that is this
      # service's fault, not the caller's, so it is never a session_invalid
      # that would sign the Mac out.
      if @token_keys.empty?
        raise Error.new(503, "unavailable", "HOSTING_TOKEN_KEYS is not set", headers: { "retry-after" => UNAVAILABLE_RETRY })
      end
      token = BEARER.match(request.header("authorization").to_s)&.[](1)
      raise Error.new(401, "session_invalid") unless token && HostingToken.verify(token, keys: @token_keys, now: @deps.now)
      raise Error.new(401, "session_invalid") if @invalid.include?(token, @deps.now)
      session = @deps.accounts.check_session(token)
      unless session
        @invalid.add(token, @deps.now)
        raise Error.new(401, "session_invalid")
      end
      account_id = session["account_id"]
      raise Error.new(403, "account_unverified") unless session["verified"]
      return account_id if read
      raise Error.new(403, "account_locked") if session["locked"]
      ensure_usable!(@store.account(account_id))
      account_id
    end

    def ensure_usable!(account)
      raise Error.new(403, "account_locked") if account["state"] == "disabled"
      raise Error.new(403, "account_deleted") if %w[tearing_down torn_down].include?(account["state"])
    end

    # --- Push grants -------------------------------------------------------

    def push_grant(request)
      fields = Http.body!(request, %w[workspace_id task_id action_id image_digest catalog_entry manifest])
      account_id = account_for!(request)
      workspace_id = Check.uuid(fields, "workspace_id")
      task_id = Check.uuid(fields, "task_id")
      action_id = Check.uuid(fields, "action_id")
      digest = Check.digest(fields, "image_digest")
      entry = Check.catalog_entry(fields["catalog_entry"])
      manifest = Check.manifest(fields["manifest"])
      refuse_past_the_bar!

      app = @store.app_for_task(account_id, workspace_id, task_id) ||
            new_app!(account_id, workspace_id, task_id, action_id, entry, manifest)
      new_app = app.delete("new") { false }
      check_binding!(app, action_id)
      raise Error.new(409, "stack_changed") unless app["stack"] == manifest["stack"]
      app = hold_web_place!(app) if app["stack"] == "web_app" && !new_app
      ensure_repository!(app["app_id"])

      now = @deps.now
      credentials = @deps.registry.push_credentials(app["app_id"], GRANT_SECONDS)
      expires_at = [now + GRANT_SECONDS, credentials[:expires_at]].compact.min
      grant = {
        "grant_id" => Ids.grant_id(@deps.random), "account_id" => account_id, "app_id" => app["app_id"],
        "workspace_id" => workspace_id, "task_id" => task_id, "action_id" => action_id,
        "image_digest" => digest, "manifest" => manifest,
        "issued_at" => Time3339.format(now), "expires_at" => Time3339.format(expires_at)
      }
      @store.put_grant(grant)
      app = take_latest_grant!(app["app_id"], grant["grant_id"], digest, account_id)

      Http.json(201, grant.slice("grant_id", "image_digest", "workspace_id", "task_id", "action_id").merge(
        "new_app" => new_app, "app" => view(app),
        "registry" => credentials[:registry], "repository" => credentials[:repository],
        "credentials" => { "username" => credentials[:username], "password" => credentials[:password] },
        "issued_at" => grant["issued_at"], "expires_at" => grant["expires_at"]
      ))
    end

    # HA-13, HA-21: at the $800 bar the budget's stop holds, and new apps
    # and new deploys, a redeploy of a live app among them, are refused
    # until the owner removes it. Live apps keep serving.
    def refuse_past_the_bar!
      raise Error.new(403, "budget_reached") if @store.new_apps_stopped?
    end

    def check_binding!(app, action_id)
      raise Error.new(409, "app_removed") if %w[removing removed].include?(app["state"])
      raise Error.new(409, "binding_mismatch") unless app["action_id"] == action_id
    end

    # On every grant, not only the app's first: when the call failed, the
    # app is made all the same, and the next grant makes the repository. A
    # removal of the app may begin meanwhile; the making is recorded first,
    # only while the app is not being removed, and the removal deletes the
    # repository once more after every recorded making has ended
    # (Remover#clear_repository). The record is ended only once the
    # repository was made; one whose call failed lasts until it expires.
    def ensure_repository!(app_id)
      use_id = @deps.random.bytes(8).unpack1("H*")
      begin
        @store.begin_repository_use(app_id, use_id, Time3339.format(@deps.now + REPOSITORY_USE_SECONDS))
      rescue ConditionFailed
        raise Error.new(409, "app_removed")
      end
      @deps.registry.ensure_repository(app_id)
      @store.end_repository_use(app_id, use_id)
    end

    # A newer grant supersedes every earlier one of the app, only while the
    # app is not being removed, its account may deploy and the digest's
    # image is not being deleted (Store#take_latest_grant): a removal or an
    # account change that came after the checks above refuses the grant
    # here, and while the image is being deleted the helper tries again
    # (Images).
    #
    # A web app's grant also needs its web app place (Store#take_web_place):
    # one the hourly mend gave back meanwhile is taken again first.
    def take_latest_grant!(app_id, grant_id, digest, account_id, tries: 2)
      web = @store.app(app_id)&.fetch("stack", nil) == "web_app"
      @store.take_latest_grant(app_id, grant_id, digest, account_id, web: web)
    rescue ConditionFailed => e
      if e.failed.include?(0)
        app = @store.app(app_id)
        raise Error.new(409, "app_removed") if app.nil? || %w[removing removed].include?(app["state"]) || tries < 2
        hold_web_place!(app)
        return take_latest_grant!(app_id, grant_id, digest, account_id, tries: tries - 1)
      end
      ensure_usable!(@store.account(account_id)) if e.failed.include?(2)
      raise Error.new(503, "unavailable", "the image is being deleted", headers: { "retry-after" => BUSY_RETRY })
    end

    # HA-18: a new app holds a place from its first grant. The limit is
    # read from the account service; the place, the name (written only if
    # absent and never given out again, HA-26), the task's binding and the
    # app are one write (Store#create_app), which also counts the name
    # toward the account's new names for the day (HA-30). The name starts
    # with a listed catalog short name or "app" (CatalogNames), and a name
    # found taken is drawn again with one more character. Returns the app,
    # with "new" true when this call made it.
    def new_app!(account_id, workspace_id, task_id, action_id, entry, manifest)
      Check.new_short_name(entry)
      short_name = CatalogNames.short_name(entry)
      limit = @deps.accounts.live_apps_limit(account_id)
      app_id = Ids.app_id(@deps.random)
      NAME_ATTEMPTS.times do |taken|
        name = Ids.app_name(short_name, @deps.random, check_words: true, length: Ids::SUFFIX_LENGTH + taken)
        app = {
          "app_id" => app_id, "account_id" => account_id, "name" => name,
          "workspace_id" => workspace_id, "task_id" => task_id, "action_id" => action_id,
          "stack" => manifest["stack"], "catalog_entry" => entry && entry.slice("id", "version"),
          "state" => "reserved", "shared" => false, "database_full" => false,
          "created_at" => Time3339.format(@deps.now)
        }
        name_entry = { "name" => name, "app_id" => app_id, "account_id" => account_id, "account_state" => "active",
                       "state" => "reserved", "stack" => manifest["stack"], "shared" => false, "gate_generation" => 1 }
        outcome = busy_tried { @store.create_app(app, name_entry, limit: limit, web_places: web_app_places) }
        return app.merge("new" => true) if outcome == :created
        # Another call made the task's app first, whatever else was refused.
        existing = @store.app_for_task(account_id, workspace_id, task_id)
        return existing.merge("new" => false) if existing
        raise Error.new(403, "app_limit_reached") if outcome == :limit
        raise Error.new(403, "name_limit_reached") if outcome == :name_limit
        refuse_web_app! if outcome == :web_places_full
        uncounted! if outcome == :uncounted
      end
      raise Error.new(503, "unavailable", "every name drawn for the app was taken", headers: { "retry-after" => BUSY_RETRY })
    end

    def web_app_places
      @deps.config.web_app_places.to_i
    end

    # The refusal, with a log line of its own that a metric filter and an
    # alarm read (infra/hosted-apps/alarms.yaml).
    def refuse_web_app!
      @deps.log.call({ "event" => "web_app_places_full", "places" => web_app_places })
      raise Error.new(403, "web_app_places_full")
    end

    # A web app found for its task holds its web app place before its
    # grant: one the hourly mend gave back (its first grant never
    # completed), or one a build that kept no count made, takes it again
    # (Store#take_web_place). Returns the app as it now is.
    def hold_web_place!(app)
      return app if app["web_place"] == true || %w[removing removed].include?(app["state"])
      outcome = busy_tried { @store.take_web_place(app, web_app_places) }
      refuse_web_app! if outcome == :full
      uncounted! if outcome == :uncounted
      @store.app(app["app_id"])
    end

    # Admission fails closed until the count is initialized: the figures
    # count every web app that holds a place and mark the count
    # initialized (Store#initialize_web_places), and the service's
    # provisioning runs them, and checks they did, before the service
    # takes traffic (infra README, Provisioning order).
    def uncounted!
      raise Error.new(503, "unavailable", "the web app places are not counted yet", headers: { "retry-after" => UNAVAILABLE_RETRY })
    end

    # Every new web app's write raises the one count item, so two at once
    # may meet in a transaction conflict (Busy): it is tried again a few
    # times, with a short pause, and then answered 503 unavailable.
    BUSY_TRIES = 4
    BUSY_PAUSE = 0.05

    def busy_tried
      BUSY_TRIES.times do |i|
        return yield
      rescue Busy
        @deps.sleeper.call(BUSY_PAUSE * (2**i)) if i < BUSY_TRIES - 1
      end
      raise Error.new(503, "unavailable", "the hosting service is busy", headers: { "retry-after" => BUSY_RETRY })
    end

    # --- Deploys -----------------------------------------------------------

    def start_deploy(request)
      fields = Http.body!(request, %w[grant_id image_digest])
      account_id = account_for!(request)
      grant_id = Check.pattern(fields["grant_id"], Ids::GRANT_ID, "grant_id")
      digest = Check.digest(fields, "image_digest")
      grant = @store.grant(grant_id)
      raise Error.new(404, "not_found") unless grant && grant["account_id"] == account_id
      raise Error.new(409, "digest_mismatch") unless grant["image_digest"] == digest
      return started_deploy(grant["deploy_id"]) if grant["deploy_id"]
      # A Waive revoked it before it had a deploy: nothing is to start.
      raise Error.new(409, "grant_superseded", "the grant was waived") if grant["revoked"]

      app = @store.app(grant["app_id"])
      raise Error.new(409, "app_removed") if %w[removing removed].include?(app["state"])
      raise Error.new(409, "grant_superseded") unless app["latest_grant_id"] == grant_id
      raise Error.new(409, "grant_expired") if @deps.now > Time.iso8601(grant["expires_at"])
      refuse_past_the_bar!
      raise Error.new(409, "image_not_found") unless @deps.registry.image(app["app_id"], digest)

      now = Time3339.format(@deps.now)
      deploy_id = Ids.deploy_id(@deps.random)
      deploy = @store.bind_deploy(grant_id, {
                                    "deploy_id" => deploy_id, "grant_id" => grant_id,
                                    "app_id" => app["app_id"], "account_id" => account_id,
                                    "image_digest" => digest, "state" => "queued", "step" => "image",
                                    "step_started_at" => now, "started_at" => now
                                  })
      # A Waive took the whole app after the checks above, before the binding.
      raise Error.new(409, "app_removed") if deploy == :app_removed
      # A Waive revoked the grant, or a newer grant replaced it, after the
      # checks above, before the binding.
      raise Error.new(409, "grant_superseded") unless deploy
      # Another call bound the grant first: that deploy is the grant's one,
      # answered as a repeated start, whose worker is asked again while it
      # is queued (that call may have stopped before asking it).
      return started_deploy(deploy["deploy_id"]) unless deploy["deploy_id"] == deploy_id

      @deps.functions.invoke_async(@deps.config.deploy_function_name, { "deploy_id" => deploy_id })
      Http.json(202, Views.deploy(deploy, @store, @deps.config))
    end

    # The grant already started a deploy. One still queued may be one
    # whose start answered nothing after its binding was written (a lost
    # answer, or a worker request that never went), so its worker is asked
    # again; a second delivery of a deploy that already began stops at its
    # first step that another delivery holds (Deployer).
    def started_deploy(deploy_id)
      deploy = settled(@store.deploy(deploy_id))
      @deps.functions.invoke_async(@deps.config.deploy_function_name, { "deploy_id" => deploy_id }) if deploy["state"] == "queued"
      Http.json(200, Views.deploy(deploy, @store, @deps.config))
    end

    def read_deploy(request, deploy_id)
      account_id = account_for_read!(request)
      deploy = Ids::DEPLOY_ID.match?(deploy_id) && @store.deploy(deploy_id)
      raise Error.new(404, "not_found") unless deploy && deploy["account_id"] == account_id
      Http.json(200, Views.deploy(settled(deploy), @store, @deps.config))
    end

    # The deploy, failed first if it has no worker left (Store#settle_deploy).
    # Its app is read before that write: a deploy of an app this release
    # may not work on (UnsupportedFormat) is refused with nothing written.
    def settled(deploy)
      @store.app(deploy["app_id"])
      @store.settle_deploy(deploy)
    end

    def account_for_read!(request)
      account_for!(request, read: true)
    end

    # --- A task's app: read, Share, rename, Remove app ---------------------

    def app_call(request, method, workspace_id, task_id, suffix)
      raise Error.new(404, "not_found") unless Check::UUID.match?(workspace_id) && Check::UUID.match?(task_id)

      case [method, suffix]
      when ["GET", nil]
        account_id = account_for_read!(request)
        app = @store.app_for_task(account_id, workspace_id, task_id) or raise Error.new(404, "not_found")
        Http.json(200, { "app" => view(app) })
      when ["PUT", "/share"]
        fields = Http.body!(request, %w[action_id shared share_sequence])
        account_id = account_for!(request)
        sequence = fields["share_sequence"].nil? ? nil : Check.sequence(fields, "share_sequence")
        app = bound_app!(account_id, workspace_id, task_id, Check.uuid(fields, "action_id"))
        set_share(app, Check.boolean(fields, "shared"), sequence)
      when ["PUT", "/name"]
        raise Error.new(404, "not_found") unless @deps.config.renames_enabled
        fields = Http.body!(request, %w[action_id prefix rename_sequence])
        account_id = account_for!(request)
        sequence = Check.sequence(fields, "rename_sequence")
        prefix = Check.rename_prefix(fields["prefix"])
        app = bound_app!(account_id, workspace_id, task_id, Check.uuid(fields, "action_id"))
        app = Renaming.new(@deps).owner(app, prefix, sequence)
        Http.json(200, { "app" => view(app) })
      when ["POST", "/remove"]
        fields = Http.body!(request, %w[action_id grant_id])
        account_id = account_for_read!(request)
        app = bound_app!(account_id, workspace_id, task_id, Check.uuid(fields, "action_id"), removed_ok: true)
        grant_id = fields["grant_id"]
        grant_id = Check.pattern(grant_id, Ids::GRANT_ID, "grant_id") unless grant_id.nil?
        remove(app, grant_id)
      else
        raise Error.new(404, "not_found")
      end
    end

    def bound_app!(account_id, workspace_id, task_id, action_id, removed_ok: false)
      app = @store.app_for_task(account_id, workspace_id, task_id) or raise Error.new(404, "not_found")
      raise Error.new(409, "binding_mismatch") unless app["action_id"] == action_id
      raise Error.new(409, "app_removed") if !removed_ok && %w[removing removed].include?(app["state"])
      app
    end

    # Share writes the app and its name entry in one transaction
    # (Store#write_share), so the two never disagree on Share: a write
    # that fails, or meets another, leaves both as they were, and the
    # helper's retry makes it.
    #
    # An admin's Make private holds until an admin clears it (AD-7): the
    # app's flag, or its account's hold, which covers every app of the
    # account, a new one included. Share on writes only while neither
    # record is flagged and the account is not held, so a Make private of
    # this app or of another app of the account that lands after Share read
    # the app still wins, with 409 admin_private.
    #
    # sequence: the Leverage API's change sequence of this Share (FR-187),
    # or nil from a Mac build that sends none, which is applied as before
    # and leaves the last applied sequence as it is. A Share whose sequence
    # is lower than the last applied (SHARE_SEQUENCE) on either record, or
    # equal to it with the other value, changes nothing and answers 200
    # with the app as it is, so an older Share that arrives after a newer
    # one never lands. A sequenced Share writes both records with its
    # sequence, also when the value is already theirs, only while each
    # holds a lower one or this same Share: its own retry, with the same
    # sequence and value, writes again and mends what an earlier failure
    # left.
    #
    # Share off of a shared static site withdraws it from the edge, and a
    # withdrawal that fails fails the call (EdgeSites): the records are
    # written and the name entry marked, so the retry, with a sequence or
    # without, writes again and withdraws it.
    #
    # Share writes only while the app still has the name it read (HA-28): a
    # rename that lands in between refuses the write, and Share runs again
    # on the app as it now is, so it reaches the new name, never the one
    # the app left.
    def set_share(app, shared, sequence = nil, tries: SHARE_TRIES)
      raise Error.new(409, "app_not_live") unless app["state"] == "live"
      entry = @store.name(app["name"])
      # The app as read may predate the newer Share its name entry shows.
      return Http.json(200, { "app" => view(@store.app(app["app_id"])) }) if superseded?(app, entry, sequence, shared)
      raise Error.new(409, "admin_private") if shared && (app["admin_private"] == true || @store.admin_hold?(app["account_id"]))
      if sequence || app["shared"] != shared || entry.nil? || entry["shared"] != shared || entry[EdgeSites::STALE] == true
        stamp = sequence ? { SHARE_SEQUENCE => sequence } : {}
        condition = sequence ? { older: { SHARE_SEQUENCE => [sequence, { "shared" => shared }] } } : {}
        app_set = { "shared" => shared }.merge(stamp)
        if shared
          condition = condition.merge(not_in: { "admin_private" => [true] })
          app_set["shared_at"] = Time3339.format(@deps.now) unless app["shared"] == true
        else
          app_set["shared_at"] = nil
        end
        app = @store.write_share(app, entry, app_set: app_set, name_set: { "shared" => shared }.merge(stamp),
                                             condition: condition, check_hold: shared)
      end
      Http.json(200, { "app" => view(app) })
    rescue ConditionFailed
      # Nothing was written. A newer Share wrote first, the app or its
      # name entry went, or, for Share on, an admin's Make private or hold
      # landed.
      current = @store.app(app["app_id"])
      raise Error.new(404, "not_found") if current.nil?
      raise Error.new(409, "app_removed") if %w[removing removed].include?(current["state"])
      return set_share(current, shared, sequence, tries: tries - 1) if current["name"] != app["name"] && tries > 1
      now = @store.name(current["name"])
      raise Error.new(404, "not_found") if now.nil?
      return Http.json(200, { "app" => view(current) }) if superseded?(current, now, sequence, shared)
      raise Error.new(409, "admin_private") if shared
      raise Error.new(503, "unavailable", "the app changed while Share ran", headers: { "retry-after" => BUSY_RETRY })
    rescue Busy
      raise Error.new(503, "unavailable", "another write of the app ran at once", headers: { "retry-after" => BUSY_RETRY })
    end

    # Shares of one call, each on the app as read, before it is answered:
    # one more for each rename that lands while it runs.
    SHARE_TRIES = 3

    # The attribute of the app and of its name entry that holds the
    # sequence of the last sequenced Share written to it.
    SHARE_SEQUENCE = "share_sequence".freeze

    # Whether the app or its name entry has had a Share with a higher
    # sequence than this one written to it, or one with this sequence and
    # the other value.
    def superseded?(app, entry, sequence, shared)
      return false if sequence.nil?
      [app, entry].any? do |item|
        applied = item && item[SHARE_SEQUENCE]
        applied.is_a?(Numeric) && (applied > sequence || (applied == sequence && item["shared"] != shared))
      end
    end

    def view(app)
      Views.app(app, @deps.config, held: @store.admin_hold?(app["account_id"]))
    end

    # A Waive chooses between the whole app and the deploy's own from the
    # app as read; when the app changed before its mark (a newer deploy
    # went live), it chooses again from the app as it now is.
    def remove(app, grant_id)
      remover = Remover.new(@deps)
      return removal_response(remover.start(app), "app") unless grant_id

      # A grant is kept from its issue as long as its app's record, so one
      # not found here is a grant of another app or one that never was.
      grant = @store.grant(grant_id)
      raise Error.new(404, "grant_not_found") unless grant && grant["app_id"] == app["app_id"]
      WAIVE_TRIES.times do
        outcome = remover.remove_deploy(app, grant)
        return removal_response(outcome[:app], "deploy", outcome[:done]) if outcome[:scope] == "deploy"
        # The whole app goes: its first deploy never went live, or this is it.
        begin
          return removal_response(remover.start(app, as_read: app), "app")
        rescue Remover::Changed
          app = @store.app(app["app_id"])
        end
      end
      raise Error.new(503, "unavailable", "the app is changing", headers: { "retry-after" => BUSY_RETRY })
    rescue Busy
      # The Waive's snapshot, or a write, met another transaction on the
      # same items: worth asking again.
      raise Error.new(503, "unavailable", "another write of the app ran at once", headers: { "retry-after" => BUSY_RETRY })
    end

    WAIVE_TRIES = 3

    def removal_response(app, scope, done = app["state"] == "removed")
      Http.json(done ? 200 : 202, {
                  "removal" => { "state" => done ? "done" : "running", "scope" => scope },
                  "app" => view(app)
                })
    end

    # A key's public half never changes, so each is read from KMS once per
    # execution environment.
    def keys
      Http.json(200, { "keys" => @deps.config.receipt_keys.map do |key|
        public_key = (@public_keys[key["key_arn"]] ||= [@deps.signer.public_key(key["key_arn"])].pack("m0"))
        { "key_id" => key["key_id"], "status" => key["status"], "algorithm" => "ECDSA_SHA_256", "curve" => "P-256",
          "public_key" => public_key }
      end })
    end
  end

  # The JSON shapes of hosting-api.md.
  module Views
    module_function

    # held: the account's admin hold, which Share treats as the app's own
    # admin_private.
    def app(app, config, held: false)
      {
        "app_id" => app["app_id"], "name" => app["name"], "address" => config.address(app["name"]),
        "workspace_id" => app["workspace_id"], "task_id" => app["task_id"], "action_id" => app["action_id"],
        "stack" => app["stack"], "state" => app["state"], "shared" => app["shared"] == true,
        "admin_private" => app["admin_private"] == true || held, "database_full" => app["database_full"] == true,
        "live_image_digest" => app["live_digest"], "deployed_at" => app["deployed_at"]
      }
    end

    def deploy(deploy, store, config)
      {
        "deploy_id" => deploy["deploy_id"], "grant_id" => deploy["grant_id"], "image_digest" => deploy["image_digest"],
        "state" => deploy["state"], "step" => deploy["step"], "step_started_at" => deploy["step_started_at"],
        "started_at" => deploy["started_at"], "finished_at" => deploy["finished_at"],
        "failure" => deploy["failure"], "receipt" => deploy["receipt"],
        "app" => store.app(deploy["app_id"]).then { |record| app(record, config, held: store.admin_hold?(record["account_id"])) }
      }
    end
  end
end
