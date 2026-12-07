module Hosting
  # The hosting service's records, the name table and the figures, in three
  # DynamoDB tables (ADR 0030, Hosting service). The key-value adapter
  # (lib/hosting/aws/dynamo.rb, or a fake) knows the tables; this class
  # knows the items.
  #
  # Conditions are a small language both adapters implement, every part
  # ANDed: absent: true (no item), exists: true, equals: {attr => value},
  # below: {attr => n} (attr missing or less than n), not_in: {attr =>
  # [values]} (attr missing or none of them).
  class Store
    KEYS = { names: %w[name], records: %w[pk sk], figures: %w[app_id day] }.freeze
    STOP = { "pk" => "STOP", "sk" => "STOP" }.freeze
    # The count of web app places promised (create_app).
    WEB_APP_PLACES = { "pk" => "WEB_APP_PLACES", "sk" => "WEB_APP_PLACES" }.freeze
    # The last date the hourly figures folded whole (figures_folded_through).
    FIGURES_FOLDED = { "pk" => "FIGURES", "sk" => "FOLDED" }.freeze
    # When app code last ran outside the router, and when the database
    # guard last sent statements (Jobs#guard_path).
    APP_ACTIVITY = { "pk" => "GUARD", "sk" => "APP_ACTIVITY" }.freeze
    GUARD_SENT = { "pk" => "GUARD", "sk" => "SENT" }.freeze
    # The app's attribute that says the app has been live: written true
    # by every switch, in the switch's own transaction (switch!), and
    # never removed, whatever happens to the deploy that switched (a
    # later switch, a withdrawal of its route, a Waive, a revoked grant).
    # From the first switch on, visitors may have used the app and its
    # database may hold what they stored, so a Waive of any grant never
    # drops the database or the login, whoever made them. They go only
    # with the app: at its removal, or with the removal of the one
    # deploy it has ever been live through (FIRST_LIVE_GRANT; ADR 0035,
    # item 5). An app without it never served anyone.
    LIVE_BEFORE = "live_before".freeze

    # Which grant's deploy the app has been live through, two records
    # that are never removed either. The app's first switch writes its
    # grant (FIRST_LIVE_GRANT); a later switch, which is another grant's
    # (a grant has one deploy, and it switches once), writes LIVE_AGAIN.
    # While only one grant's deploy has ever been live, the app and what
    # it holds are that deploy's alone, so the removal of that grant's
    # deploy may take the whole app (Remover#whole_app?); once a second
    # has, no removal of one grant's deploy does.
    FIRST_LIVE_GRANT = "first_live_grant_id".freeze
    # How many removals of one grant's deploy have ended on the app
    # (finish_deploy_removal).
    REMOVALS_ENDED = "removals_ended".freeze
    LIVE_AGAIN = "live_again".freeze

    # What a switch of grant_id's deploy adds to the app, from the app
    # as the deploy worker read it. Only the app's newest grant's deploy
    # switches, and the worker read the app after its grant was issued,
    # so no other switch came between that read and this one.
    def self.live_record(app, grant_id)
      return { LIVE_BEFORE => true, FIRST_LIVE_GRANT => grant_id } unless been_live?(app)
      app[FIRST_LIVE_GRANT] == grant_id ? { LIVE_BEFORE => true } : { LIVE_BEFORE => true, LIVE_AGAIN => true }
    end

    # The one grant whose deploy the app has been live through, nil when
    # it never was, when a second grant's has been too, or when the first
    # was not recorded.
    def self.only_live_grant(app)
      app[LIVE_AGAIN] == true ? nil : app[FIRST_LIVE_GRANT]
    end

    # Whether the app has been live. An app that is live always carries
    # the record; its state is read too, so that no reader takes a live
    # app for one that never served.
    def self.been_live?(app)
      app[LIVE_BEFORE] == true || app["state"] == "live"
    end

    # On a reserved app whose route was withdrawn from a deploy: that
    # deploy's ID, until a restore or the next switch (restore!, switch!).
    WITHDRAWN_BY = "withdrawn_deploy_id".freeze
    # On a web app, the grant whose deploy made its function, recorded
    # once it was made (confirm_resource), so a Waive of another grant
    # never takes it with the whole app (Remover#remove_deploy,
    # Remover#start). It is ownership only with its confirmed mark
    # (RESOURCE_CONFIRMED, Store.owner): a grant recorded without the mark
    # is a claim to reconcile (Store.claim).
    RESOURCE_GRANTS = { function: "function_grant_id" }.freeze
    RESOURCE_CONFIRMED = { function: "function_owner_confirmed" }.freeze
    # The making of the function in progress, recorded before its first
    # operation (begin_resource): "<grant_id>/<attempt>".
    RESOURCE_ATTEMPTS = { function: "function_attempt" }.freeze

    # The app's database lease (DatabaseLease): its holder, the time until
    # which it is held, and the fence, one more on every taking, which is
    # the holder's token and is never removed.
    DATABASE_LEASE = "database_lease".freeze
    DATABASE_LEASE_UNTIL = "database_lease_until".freeze
    DATABASE_FENCE = "database_fence".freeze
    # The grant whose deploy worker, holding the lease, found the login
    # (LOGIN_MAKER) or the database (DATABASE_MAKER) not there and made it
    # (record_database_maker): each its own, since a deploy may make the
    # login and stop before the database, and another make the database.
    # The only grant a Waive may drop that one for
    # (Remover#settle_database!).
    LOGIN_MAKER = "database_login_maker".freeze
    DATABASE_MAKER = "database_maker".freeze
    MAKERS = { login: LOGIN_MAKER, database: DATABASE_MAKER }.freeze
    # Set under the lease before a CREATE DATABASE is sent, the one making
    # statement no fence can stop: the time, in seconds since the epoch,
    # by which it has certainly run or been given up (DatabaseLease#making).
    # Removed once the statement answered. No removal of the app, or of a
    # deploy of it, is done before it has passed (Remover#landed!).
    DATABASE_MAKING_UNTIL = "database_making_until".freeze

    # A Waive's mark on an app that has never been live, while it drops
    # the database or login its grant made: the Waive's grant, written
    # under the lease only while the app has still never been live
    # (mark_waive_dropping), and removed with the Waive's last write
    # (finish_deploy_removal). No switch commits while it is there
    # (switch!): the switch holds no lease, so the two are ordered by
    # these two conditional writes, and whichever commits first wins.
    WAIVE_DROPPING = "waive_dropping".freeze

    # The format of an app record, written when the app is made. The
    # first deployment of the hosting service is ADR 0035's code or later,
    # and no earlier release may run on its tables: a record with no
    # format, or another one, is refused (app, take_database_lease), since
    # nothing in it says who made the app's login and database.
    FORMAT = 1

    # edge: the key value store CloudFront's viewer function reads
    # (EdgeSites), or nil where a function never writes a name entry.
    # clock: the time a deploy is judged stale by (DEPLOY_STALE_SECONDS).
    # build: the deployment of the service the count of web app places is
    # recounted under, a String or something that answers it when called
    # (Generation: the control function's revision, which every update of
    # the stack moves on). The count admits only while the deployment
    # that last recounted it is the current one (initialize_web_places),
    # so a release that ignored the count, run in between, is caught up
    # with before any admission. nil in a function that admits nothing
    # and recounts nothing.
    def initialize(kv, edge: nil, log: ->(_line) {}, clock: -> { Time.now.utc }, build: nil)
      @kv = kv
      @edge = edge
      @log = log
      @clock = clock
      @build = build
    end

    attr_reader :kv, :edge, :build

    # The current deployment (build), read once by each caller that needs
    # it, so one admission or one pass compares and writes one value.
    def generation
      @build.respond_to?(:call) ? @build.call : @build
    end

    # --- Accounts ----------------------------------------------------------

    def account(account_id)
      { "account_id" => account_id, "state" => "active", "state_version" => 0, "places" => 0 }
        .merge(@kv.get(:records, account_key(account_id)) || {})
    end

    # HA-18: take a place under the limit, atomically, so two grants at once
    # cannot both pass it.
    def reserve_place(account_id, limit)
      # An account with no record yet passes `below`, so a limit of 0
      # (Hosted apps off, FR-196) is refused here.
      return false unless limit.positive?

      write = place_write(account_id, limit)
      @kv.update(:records, write[:key], set: write[:set], add: write[:add], condition: write[:condition])
      true
    rescue ConditionFailed
      false
    end

    def release_place(account_id)
      @kv.update(:records, account_key(account_id), add: { "places" => -1 }, condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    # Applies a state only if its version is newer (hosting-api.md, "Set an
    # account's state"). Returns the account as it now is.
    def set_account_state(account_id, state, version)
      @kv.update(:records, account_key(account_id),
                 set: { "account_id" => account_id, "state" => state, "state_version" => version },
                 condition: { below: { "state_version" => version }, not_in: { "state" => %w[tearing_down torn_down] } })
    rescue ConditionFailed
      account(account_id)
    end

    # An admin's Make private holds the whole account until Allow share
    # (AD-7): while it is set, no app of the account may be shared.
    def set_admin_hold(account_id, held)
      @kv.update(:records, account_key(account_id), set: { "account_id" => account_id, "admin_hold" => held })
    end

    # The condition, on the account record, that no admin hold is set.
    def unheld(account_id)
      [:records, account_key(account_id), { not_in: { "admin_hold" => [true] } }]
    end

    def admin_hold?(account_id)
      account(account_id)["admin_hold"] == true
    end

    def mark_account(account_id, state)
      @kv.update(:records, account_key(account_id), set: { "account_id" => account_id, "state" => state })
    end

    # --- Apps --------------------------------------------------------------

    def app(app_id)
      Store.supported!(@kv.get(:records, app_key(app_id)))
    end

    # The condition of a scheduled job's write about an app it read
    # earlier in its run (update_app_figures, put_day): the record is there
    # in this release's format and the app is live or reserved.
    WORKED_ON = { exists: true, equals: { "format" => FORMAT }, not_in: { "state" => %w[removing removed] } }.freeze

    # The app record, when this release may work on it (FORMAT).
    def self.supported!(app)
      return app if app.nil? || app["format"] == FORMAT
      raise UnsupportedFormat, "app #{app["app_id"]} has format #{app["format"].inspect}, not #{FORMAT}"
    end

    # Apps whose removal has not ended, for the hourly sweep.
    def removing_apps
      all_apps.select { |app| app["state"] == "removing" }
    end

    def app_for_task(account_id, workspace_id, task_id)
      binding = @kv.get(:records, task_key(account_id, workspace_id, task_id))
      binding && app(binding["app_id"])
    end

    # The account's apps. One of another format is refused, as when it
    # is read alone (app): nothing is listed, counted or removed for the
    # account over a record this release may not work on.
    def apps_for_account(account_id)
      @kv.query(:records, index: "by-account", key: { "gsi1pk" => "ACCOUNT##{account_id}" })
         .select { |item| item["sk"] == "APP" }.each { |app| Store.supported!(app) }
    end

    # The account's number of apps in the live state, counted on the
    # by-account index when asked (AD-4), within timeout seconds; nil when
    # the count did not finish in time. Nothing keeps a running count.
    def live_app_count(account_id, timeout:)
      @kv.count(:records, index: "by-account", key: { "gsi1pk" => "ACCOUNT##{account_id}" }, equals: { "state" => "live" },
                          timeout: timeout)
    end

    # Every row of the records table that belongs to an app this
    # release may work on (FORMAT), and the IDs of the apps it may not:
    # the one way a job reads rows in bulk (all_apps, all_deploys,
    # running_deploy_removals, web_apps). The format is read before
    # anything else of a record. An app of another format (a newer
    # release made it, and the service was rolled back) is logged, and
    # every row of it, its deploys and grants included, is left out, so
    # no job invokes, settles, sweeps or writes to anything of it, and
    # the jobs still do the others' work.
    def workable_rows(consistent: false)
      rows = @kv.scan(:records, consistent: consistent)
      unsupported = rows.select { |item| item["sk"] == "APP" && item["format"] != FORMAT }.map { |app| app["app_id"] }
      unsupported.each { |app_id| @log.call({ "event" => "app_format_unsupported", "app_id" => app_id }) }
      return [rows, unsupported] if unsupported.empty?
      [rows.reject { |item| unsupported.include?(item["app_id"]) || unsupported.include?(item["pk"].to_s.delete_prefix("APP#")) },
       unsupported]
    end

    # Every app this release may work on, for the scheduled jobs.
    def all_apps
      workable_rows.first.select { |item| item["sk"] == "APP" }
    end

    # A scheduled job's write of what it computed for an app (the hourly
    # figures), from the app as read earlier in its run: only while the
    # record is there in this release's format and still live or
    # reserved (WORKED_ON), so it never writes a summary back onto an
    # app whose removal began meanwhile (finish_removal clears it).
    # Returns nil when it is not written.
    def update_app_figures(app_id, set)
      update_app(app_id, set: set, condition: WORKED_ON)
    rescue ConditionFailed
      nil
    end

    # A new app (HA-18, HA-26): its place under the limit, its name, its
    # task's binding and the app itself, in one transaction, so no failure
    # or timeout leaves a place taken, a name claimed or a task bound
    # without the app. A web app also takes one of the service's web app
    # places (web_places, Config#web_app_places) in the same transaction,
    # and is marked as holding it ("web_place"), so the count of promised
    # places is never read apart from the write that changes it. Returns
    # :created, or why it was refused: :task_bound (another call made the
    # task's app), :limit (no place left, or the account may not take
    # one), :web_places_full (the count, read after the refusal, has no
    # place left), :uncounted (the count is not initialized yet,
    # reconcile_web_places does it), :name_limit (the account made
    # NEW_NAMES_PER_DAY new names today, names_day_write) or :name_taken.
    # A refusal of the count
    # whose read shows room (the count was initialized, or a place given
    # back, meanwhile) is tried again, CLAIM_TRIES times in all, and then
    # raises Busy.
    def create_app(app, name_entry, limit:, web_places: 0)
      return :limit unless limit.positive?

      web = app["stack"] == "web_app"
      return :web_places_full if web && !web_places.positive?

      account_id = app["account_id"]
      app = app.merge("format" => FORMAT)
      app = app.merge("web_place" => true) if web
      generation = self.generation if web
      writes = [
        { update: :records, **place_write(account_id, limit) },
        { put: :names, item: name_entry, condition: { absent: true } },
        { put: :records, item: task_key(account_id, app["workspace_id"], app["task_id"]).merge("app_id" => app["app_id"]),
          condition: { absent: true } },
        { put: :records, item: app.merge(app_key(app["app_id"]), "gsi1pk" => "ACCOUNT##{account_id}",
                                                                 "gsi1sk" => "APP##{app["app_id"]}") }
      ]
      counter = writes.length if web
      writes << counter_write(1, below: web_places, admit: true, generation: generation) if web
      day = writes.length
      writes << names_day_write(account_id)
      CLAIM_TRIES.times do
        @kv.write_all(writes)
        return :created
      rescue ConditionFailed => e
        return :task_bound if e.failed.include?(2)
        return :limit if e.failed.include?(0)
        return :name_limit if e.failed.include?(day)
        if web && e.failed.include?(counter)
          room = web_places_room(web_places, generation: generation)
          return room unless room == :room
        end
        return :name_taken if e.failed.include?(1)
        raise unless web && e.failed.include?(counter)
      end
      raise Busy, "the web app places' count kept changing"
    end

    # A claim of the count refused this many times, each time with room
    # read after it, is answered busy.
    CLAIM_TRIES = 3

    # HA-30: the new app names an account may make in a UTC day.
    NEW_NAMES_PER_DAY = 50

    # The account's count of new names for the day (create_app), raised
    # only below NEW_NAMES_PER_DAY, and deleted by the table's time to live
    # a day after the day ends.
    def names_day_write(account_id)
      now = @clock.call.utc
      day = Time.utc(now.year, now.month, now.day)
      { update: :records, key: { "pk" => "ACCOUNT##{account_id}", "sk" => "NAMES##{day.strftime("%Y-%m-%d")}" },
        set: { "ttl" => day.to_i + (2 * 86_400) }, add: { "names" => 1 },
        condition: { below: { "names" => NEW_NAMES_PER_DAY } } }
    end

    # What the count shows after a claim of it was refused: :uncounted
    # while it is not initialized under the current deployment (counted?),
    # :web_places_full with no place left, :room otherwise. count: the
    # count item as already read, if it was; generation: the deployment
    # as the caller read it.
    def web_places_room(places, count = @kv.get(:records, WEB_APP_PLACES), generation: nil)
      return :uncounted unless counted?(count, generation)
      count.fetch("places", 0) < places ? :room : :web_places_full
    end

    # Whether the count item is initialized, under the current deployment
    # (generation, read now when not given) when the store knows its
    # build.
    def counted?(count, generation = nil)
      return false unless !count.nil? && count["initialized"] == true
      @build.nil? || count["build"] == (generation || self.generation)
    end

    # The web app places promised: one for each web app made and not yet
    # removed.
    def web_app_places_taken
      @kv.get(:records, WEB_APP_PLACES).to_h.fetch("places", 0)
    end

    # Whether the count has been initialized (initialize_web_places): until
    # then every move of it is refused, and admission fails closed.
    def web_places_initialized?
      counted?(@kv.get(:records, WEB_APP_PLACES))
    end

    # A move of the count, only while it is initialized: an ADD on an
    # absent item would make one that counts only this move, and one on an
    # item still being initialized would be lost when the initialization
    # writes the count it made from the marks. admit: a new place, taken
    # only while this deployment recounted the count (initialize_web_places).
    # Every move also counts itself ("moves"), so the hourly recount knows
    # whether the count moved while it read the marks
    # (recount_web_places).
    def counter_write(change, below: nil, admit: false, generation: nil)
      condition = { equals: { "initialized" => true } }
      condition[:equals]["build"] = generation || self.generation if admit && @build
      condition[:below] = { "places" => below } if below
      { update: :records, key: WEB_APP_PLACES, add: { "places" => change, "moves" => 1 }, condition: condition }
    end

    # The end of an app's removal (Remover#run): the app becomes removed,
    # its account's place comes back and, while it holds one, its web app
    # place too, in one transaction, only while the app is still removing
    # with the mark it was read with. A lost answer leaves all of it or
    # none, so a retry that finds the app removed has nothing to give back,
    # and one that finds it removing gives back what is still held. While
    # the count is not initialized the app keeps its mark, so the
    # initialization counts it and the hourly mend gives it back.
    # The app's 7-day summary goes with it (HA-20): a removed app an admin
    # made private is still read, with no visitor figures.
    def finish_removal(app, removed_at:, counted: true)
      web = counted && app["web_place"] == true
      set = { "state" => "removed", "shared" => false, "removed_at" => removed_at }
      set["web_place"] = false if web
      writes = [
        { update: :records, key: app_key(app["app_id"]), set: set, remove: ["figures"],
          condition: { equals: { "state" => "removing", "web_place" => app["web_place"] } } },
        { update: :records, key: account_key(app["account_id"]), add: { "places" => -1 } }
      ]
      writes << counter_write(-1) if web
      @kv.write_all(writes)
    rescue ConditionFailed => e
      raise unless web && e.failed == [2] && !web_places_initialized?
      finish_removal(app, removed_at: removed_at, counted: false)
    end

    # A reserved app's first grant may never have completed (its
    # repository or its credentials failed, and the owner waived the
    # action, so nothing asks again). Past this long after the app was
    # made, the grant call has certainly ended (the control function's
    # timeout is 29 seconds).
    ABANDONED_AFTER = 3600

    # Whether a web app holds a web app place: from its making until its
    # removal ends, whatever its route (an app whose route was withdrawn,
    # Store#withdraw_route!, keeps its function and database, and its
    # place), except a reserved one whose first grant never completed (no
    # grant, made ABANDONED_AFTER ago). Such a reservation, once it has
    # given its place back (marked false), keeps that through its
    # removal: it never had a grant nor went live, so its removal ends
    # with nothing a place was kept for.
    def holds_web_place?(app, now)
      return false if app["state"] == "removed"
      return false if app["state"] == "removing" && app["web_place"] == false && !committed_web_place?(app)
      !(app["state"] == "reserved" && app["latest_grant_id"].nil? && Time.iso8601(app["created_at"]) < now - ABANDONED_AFTER)
    end

    # Whether an app's place is already committed, so that it holds one
    # whatever its mark says: it has a grant, or has been live.
    def committed_web_place?(app)
      !app["latest_grant_id"].nil? || app["state"] == "live" || app[LIVE_BEFORE] == true
    end

    # The hourly figures' pass over the web app places (Jobs#figures):
    # the count is initialized first when it is not, or when another deployment
    # last recounted it (initialize_web_places), and then each web app's
    # mark is made to say whether it holds a place (holds_web_place?),
    # with the count moved by the same transaction, each only while the
    # app is still as read. So a build that kept no count (an upgrade or a
    # rollback) is caught up with, and an app made, granted or removed
    # meanwhile keeps what its own write gave it:
    #
    # - a web app that holds a place and is not marked as holding it (no
    #   mark, or false: a build without the count granted or deployed it
    #   after its place was given back) is marked and counted;
    # - one that holds none and is marked gives its place back;
    # - one that holds none and has no mark (an abandoned reservation a
    #   build without the count made) is marked false, with the count
    #   left as it is: it never raised it.
    #
    # An app whose write is refused or meets another transaction is read
    # again and tried again, CLAIM_TRIES times; one still not mended then
    # is counted as skipped, and the figures invocation fails (Jobs). Last,
    # the count is compared with a full recount of the marks
    # (recount_web_places).
    #
    # Returns the counts of places taken and given back, of marks recorded
    # with no move, of apps skipped, and whether this pass initialized the
    # count. Raises when the count could not be initialized.
    def reconcile_web_places(now)
      generation = self.generation
      initialized = initialize_web_places(now, generation)
      counts = { "taken" => 0, "released" => 0, "recorded" => 0, "skipped" => 0 }
      web_apps.each do |app|
        outcome = mend_web_place(app, now)
        counts[outcome] += 1 if outcome
      end
      counts.merge("recounted" => recount_web_places(generation) ? 1 : 0, "initialized" => initialized)
    end

    # One app's mend: "taken", "released", "recorded", nil with nothing to
    # do, or "skipped".
    def mend_web_place(app, now)
      CLAIM_TRIES.times do
        mark = app["web_place"]
        holds = holds_web_place?(app, now)
        return nil if mark == holds
        change = if holds then 1
                 elsif mark == true then -1
                 else 0
                 end
        writes = [mark_write(app, holds)]
        writes << counter_write(change) unless change.zero?
        begin
          @kv.write_all(writes)
          return { 1 => "taken", -1 => "released", 0 => "recorded" }.fetch(change)
        rescue ConditionFailed, Busy
          app = self.app(app["app_id"])
          return nil unless app
        end
      end
      @log.call({ "event" => "web_place_mend_skipped", "app_id" => app["app_id"] })
      "skipped"
    end

    # A strongly consistent scan: the initialization and the recount must
    # not miss an app written just before them. An app of another format
    # is refused (UnsupportedFormat), whatever its stack says, which this
    # release cannot read: whether it holds a place can be neither judged
    # nor marked. The count is then closed (close_web_places), so no new
    # web app is admitted on a count that leaves it out, until a pass
    # counts every app again; the figures fail meanwhile.
    def web_apps
      rows, unsupported = workable_rows(consistent: true)
      unless unsupported.empty?
        close_web_places
        raise UnsupportedFormat, "apps #{unsupported.join(", ")} are of another format; the web app places are not counted"
      end
      rows.select { |item| item["sk"] == "APP" && item["stack"] == "web_app" }
    end

    # Closes an initialized count: every move of it, and so every new web
    # app, is refused until the next initialization (initialize_web_places)
    # has counted every app.
    def close_web_places
      @kv.update(:records, WEB_APP_PLACES, set: { "initialized" => false }, add: { "moves" => 1 },
                                           condition: { exists: true, equals: { "initialized" => true } })
    rescue ConditionFailed
      nil
    end

    # The write of an app's mark, only while the app is as read. Each
    # attribute is named, absent ones too: a grant that completes after the
    # read gives the app a latest_grant_id, and a release must then be
    # refused (equals with nil is attribute_not_exists).
    def mark_write(app, holds)
      { update: :records, key: app_key(app["app_id"]), set: { "web_place" => holds },
        condition: { equals: { "state" => app["state"], "latest_grant_id" => app["latest_grant_id"],
                               "web_place" => app["web_place"], "format" => FORMAT } } }
    end

    # How long one initialization holds the count (the figures function's
    # 600-second timeout and a minute for the clocks): a holder that
    # stopped has certainly ended once it has passed.
    INITIALIZE_LEASE = 660

    # Initializes the count when it is not initialized under this deployment,
    # and returns whether this call did. Until it is, no move of the count
    # admits a new place (counter_write), and while it is not initialized
    # at all every move is refused: no new web app is admitted, no place
    # is taken back and a removal keeps its mark.
    #
    # One initialization at a time: it takes the count item's lease
    # (initializer, until INITIALIZE_LEASE from now), in the same write
    # that closes a count another deployment recounted, and every mark it
    # writes, and its last write, hold only while it still holds that
    # lease. So no other pass changes a mark this one has counted; one
    # that finds the lease held raises Busy, and one whose lease another
    # took over after it passed has every write refused. It reads every
    # web app (strongly consistent), marks each as holding a place or not
    # (holds_web_place?), and then writes the number marked as holding one
    # with the initialized mark and this deployment, and gives the lease up. A
    # removal that ends meanwhile keeps its mark and is counted; the next
    # mend gives its place back.
    #
    # A pass stopped by a conflict or a failure raises, and admission stays
    # closed; the next pass, once the lease has passed, begins again and
    # rewrites only the marks that are not yet right. A pass that finds the
    # count initialized by another does nothing more.
    def initialize_web_places(now, generation = self.generation)
      count = @kv.get(:records, WEB_APP_PLACES)
      return false if counted?(count, generation)
      token = SecureRandom.uuid
      unless count
        begin
          @kv.put(:records, WEB_APP_PLACES.merge("places" => 0, "initialized" => false), condition: { absent: true })
        rescue ConditionFailed
          nil
        end
        count = @kv.get(:records, WEB_APP_PLACES)
      end
      return false unless take_initialization(count, token, now, generation)
      initialize_under_lease(token, now, generation)
      true
    rescue ConditionFailed
      # Another pass took the lease over, or initialized the count first.
      raise unless counted?(@kv.get(:records, WEB_APP_PLACES), generation)
      false
    end

    # The marks and the count, under the lease token holds. A pass that
    # fails gives the lease up, so the next one need not wait for it to
    # pass; one that stops without that (a timeout) holds it until then.
    def initialize_under_lease(token, now, generation)
      leased = { check: :records, key: WEB_APP_PLACES, condition: { equals: { "initializer" => token } } }
      places = web_apps.count do |app|
        mark_initially(app, now, leased)
      end
      @kv.update(:records, WEB_APP_PLACES, set: { "places" => places, "initialized" => true, "build" => generation }.compact,
                                           add: { "moves" => 1 }, remove: %w[initializer initializer_until],
                                           condition: { equals: { "initializer" => token } })
    rescue StandardError
      begin
        @kv.update(:records, WEB_APP_PLACES, remove: %w[initializer initializer_until], condition: { equals: { "initializer" => token } })
      rescue StandardError
        nil
      end
      raise
    end

    # The lease of the initialization, as initialize_web_places describes
    # it; a count another deployment recounted is closed in the same write.
    # Returns false when the count is initialized under this deployment by
    # then; raises Busy while another initialization holds the lease.
    def take_initialization(count, token, now, generation)
      lease = { "initialized" => false, "initializer" => token, "initializer_until" => now.to_i + INITIALIZE_LEASE }
      condition = if count["initialized"] == true
                    { equals: { "initialized" => true, "build" => count["build"] } }
                  else
                    { exists: true, not_in: { "initialized" => [true] }, below: { "initializer_until" => now.to_i } }
                  end
      @kv.update(:records, WEB_APP_PLACES, set: lease, condition: condition)
      true
    rescue ConditionFailed
      return false if counted?(@kv.get(:records, WEB_APP_PLACES), generation)
      raise Busy, "another initialization holds the web app places' count"
    end

    # One app's mark during the initialization; returns whether it holds a
    # place. An app changed since it was read is read again, a few times.
    def mark_initially(app, now, leased)
      CLAIM_TRIES.times do
        holds = holds_web_place?(app, now)
        return holds if app["web_place"] == holds
        begin
          @kv.write_all([mark_write(app, holds), leased])
          return holds
        rescue ConditionFailed => e
          # The lease was taken over: this pass stops
          # (initialize_web_places).
          raise if e.failed.include?(1)
          app = self.app(app["app_id"])
          raise "app #{app && app["app_id"]} vanished" unless app
        end
      end
      raise Busy, "a web app kept changing while the count was initialized"
    end

    # The hourly recount: the number of web apps marked as holding a place
    # (strongly consistent) against the count, read before and after the
    # marks. Every change of a mark to or from holding a place moves the
    # count in the same transaction ("moves"), so when the count is the
    # same before and after, the marks read are what it counts, and a
    # difference is real: it is logged (web_places_count_mismatch, which
    # an alarm reads) and the count is set to the recount, only while it
    # has still not moved. Returns the two numbers when they differed, nil
    # otherwise; a count that moved meanwhile is compared at the next pass.
    def recount_web_places(generation = self.generation)
      before = @kv.get(:records, WEB_APP_PLACES)
      return nil unless counted?(before, generation)
      marked = web_apps.count { |app| app["web_place"] == true }
      fields = %w[places moves initialized build]
      return nil unless @kv.get(:records, WEB_APP_PLACES).to_h.slice(*fields) == before.slice(*fields)
      return nil if marked == before.fetch("places", 0)
      @log.call({ "event" => "web_places_count_mismatch", "counted" => before.fetch("places", 0), "recounted" => marked })
      @kv.update(:records, WEB_APP_PLACES, set: { "places" => marked }, add: { "moves" => 1 },
                                           condition: { equals: { "places" => before["places"], "moves" => before["moves"],
                                                                  "initialized" => true, "build" => before["build"] } })
      { "counted" => before.fetch("places", 0), "recounted" => marked }
    rescue ConditionFailed
      nil
    end

    # A web app whose mark says it holds no place takes one, for a later
    # grant of its task, under the places, as a new app does; one whose
    # place is already committed (committed_web_place?: a grant or a live
    # route a build that kept no count gave it) is counted beyond them.
    # Only while the app is not being removed and still has the mark read.
    # Returns :taken; :full when the count, read after a refusal, has no
    # place left; :uncounted while the count is not initialized under the current
    # deployment; or :changed when the app is being removed. A refusal is
    # classified from one transactional read of the app and the count: one
    # that finds the app holding its place (a retry of the same grant took
    # it first) is :taken too; one that shows room, or an app changed
    # otherwise, is tried again, CLAIM_TRIES times in all, and then raises
    # Busy.
    def take_web_place(app, places)
      generation = self.generation
      CLAIM_TRIES.times do
        bounded = !committed_web_place?(app)
        return :full if bounded && !places.positive?
        begin
          @kv.write_all([
                          { update: :records, key: app_key(app["app_id"]), set: { "web_place" => true },
                            condition: { equals: { "web_place" => app["web_place"] }, not_in: { "state" => %w[removing removed] } } },
                          counter_write(1, below: bounded ? places : nil, admit: true, generation: generation)
                        ])
          return :taken
        rescue ConditionFailed
          now, count = @kv.get_all([[:records, app_key(app["app_id"])], [:records, WEB_APP_PLACES]])
          return :changed if now.nil? || %w[removing removed].include?(now["state"])
          return :taken if now["web_place"] == true
          room = web_places_room(places, count, generation: generation)
          return :uncounted if room == :uncounted
          return :full if room == :web_places_full && !committed_web_place?(now)
          app = now
        end
      end
      raise Busy, "the web app places' count kept changing"
    end

    # The grant that owns the app's function: one recorded
    # with the confirmed mark (confirm_resource, adopt_resource), nil
    # otherwise. A grant recorded without the mark is a claim the base
    # release wrote before what it names was made (claim), never
    # ownership.
    def self.owner(app, resource)
      grant = app[RESOURCE_GRANTS.fetch(resource)]
      grant if grant && app[RESOURCE_CONFIRMED.fetch(resource)] == true
    end

    # The making of the app's function that is still to be
    # reconciled, as [claim, legacy]: an attempt (RESOURCE_ATTEMPTS,
    # legacy false), or a grant recorded without the confirmed mark
    # (legacy true; a release before recorded it before what it names was
    # made, so nothing need be there). nil when there is none. The
    # claim's grant is Store.attempt_grant(claim) either way.
    def self.claim(app, resource)
      attempt = app[RESOURCE_ATTEMPTS.fetch(resource)]
      return [attempt, false] if attempt
      grant = app[RESOURCE_GRANTS.fetch(resource)]
      [grant, true] if grant && app[RESOURCE_CONFIRMED.fetch(resource)] != true
    end

    # Records on the app that a deploy of grant_id is about to make its
    # function (RESOURCE_ATTEMPTS), before the first operation, as
    # "<grant_id>/<attempt>", only while grant_id is the app's newest
    # grant, the app has neither an owner of it (RESOURCE_GRANTS) nor a
    # claim, and is not being removed. Its owner is recorded only once it was made (confirm_resource). A
    # claim left behind (its deploy failed or stopped) is reconciled by
    # the next deploy that needs the resource (adopt_resource,
    # clear_claim). ConditionFailed otherwise.
    def begin_resource(app_id, resource, token, grant_id)
      condition = { exists: true, equals: { RESOURCE_GRANTS.fetch(resource) => nil, RESOURCE_ATTEMPTS.fetch(resource) => nil,
                                            "latest_grant_id" => grant_id },
                    not_in: { "state" => %w[removing removed] } }
      update_app(app_id, set: { RESOURCE_ATTEMPTS.fetch(resource) => token }, condition: condition)
    end

    # The attempt token made the resource: its grant owns it now, with the
    # confirmed mark. Only while the attempt is still token's (another
    # deploy may have reconciled it meanwhile). ConditionFailed otherwise:
    # the worker then fails its deploy (Deployer#confirm!).
    def confirm_resource(app_id, resource, token)
      update_app(app_id, set: { RESOURCE_GRANTS.fetch(resource) => Store.attempt_grant(token), RESOURCE_CONFIRMED.fetch(resource) => true },
                         remove: [RESOURCE_ATTEMPTS.fetch(resource)],
                         condition: { equals: { RESOURCE_ATTEMPTS.fetch(resource) => token, RESOURCE_GRANTS.fetch(resource) => nil } })
    end

    # A claim left behind (Store.claim) whose resource is there: grant_id,
    # the grant of the deploy that found it, adopts it and owns it, with
    # the confirmed mark. Fenced as clear_claim is. ConditionFailed
    # otherwise.
    def adopt_resource(app_id, resource, claim, grant_id, legacy: false)
      reconcile_claim(app_id, resource, claim, grant_id, legacy,
                      set: { RESOURCE_GRANTS.fetch(resource) => grant_id, RESOURCE_CONFIRMED.fetch(resource) => true },
                      remove: legacy ? [] : [RESOURCE_ATTEMPTS.fetch(resource)])
    end

    # A claim left behind whose resource is not there goes. ConditionFailed
    # otherwise.
    def clear_claim(app_id, resource, claim, grant_id, legacy: false)
      reconcile_claim(app_id, resource, claim, grant_id, legacy,
                      remove: [legacy ? RESOURCE_GRANTS.fetch(resource) : RESOURCE_ATTEMPTS.fetch(resource)])
    end

    # Either reconciliation holds only while the claim is still the one
    # read, grant_id is still the app's newest grant (a superseded deploy
    # reconciles nothing) and the claim's own worker has ended
    # (claim_ended), in one transaction. A claim of grant_id itself is its
    # one deploy's, whose worker is the caller (a retry after a timeout,
    # which holds the deploy, Deployer#run_steps), so it needs no such
    # check.
    def reconcile_claim(app_id, resource, claim, grant_id, legacy, set: {}, remove: [])
      equals = if legacy
                 { RESOURCE_GRANTS.fetch(resource) => claim, RESOURCE_CONFIRMED.fetch(resource) => nil,
                   RESOURCE_ATTEMPTS.fetch(resource) => nil }
               else
                 { RESOURCE_ATTEMPTS.fetch(resource) => claim, RESOURCE_GRANTS.fetch(resource) => nil }
               end
      writes = [{ update: :records, key: app_key(app_id), set: set, remove: remove,
                  condition: { exists: true, equals: equals.merge("latest_grant_id" => grant_id),
                               not_in: { "state" => %w[removing removed] } } }]
      writes << claim_ended(claim) unless Store.attempt_grant(claim) == grant_id
      @kv.write_all(writes.compact)
    end

    # The check, in a transaction, that the worker of the deploy of the
    # claim's grant (one deploy per grant) has ended: its hold on the
    # deploy (Deployer::WORKER_UNTIL, "worker_until") is gone or has
    # passed. A worker still holding it may still be making the resource.
    # nil when the grant has no deploy: nothing ran under it.
    def claim_ended(claim)
      deploy_id = grant(Store.attempt_grant(claim))&.fetch("deploy_id", nil)
      deploy_id && { check: :records, key: deploy_key(deploy_id),
                     condition: { below: { "worker_until" => Time3339.format(@clock.call) } } }
    end

    # The grant of an attempt token, or of a legacy claim (the grant
    # itself).
    def self.attempt_grant(token)
      token.to_s.split("/", 2).first
    end

    # The other grants that own or claim the app's function, or made its
    # login or database (LOGIN_MAKER, DATABASE_MAKER): while one of them
    # is there, the app's resources are not grant_id's alone.
    def other_grants_with_resources(app, grant_id)
      function = RESOURCE_GRANTS.each_key.flat_map do |resource|
        claim, = Store.claim(app, resource)
        [Store.owner(app, resource), claim && Store.attempt_grant(claim)]
      end
      (function + MAKERS.values.map { |attribute| app[attribute] }).compact.uniq - [grant_id]
    end

    # --- The database lease (DatabaseLease) ----------------------------------

    # Takes the app's database lease for holder, only once no lease is held
    # or the last one's time has passed, on a record of this format, and
    # adds one to the fence, in one conditional write. Returns the app,
    # whose DATABASE_FENCE is the holder's token. ConditionFailed
    # otherwise. timeout: seconds the write may take (a holder with a
    # deadline, DatabaseLease); also for the renewal and the release.
    def take_database_lease(app_id, holder, seconds, timeout: nil)
      now = @clock.call.to_i
      @kv.update(:records, app_key(app_id), set: { DATABASE_LEASE => holder, DATABASE_LEASE_UNTIL => now + seconds },
                                            add: { DATABASE_FENCE => 1 },
                                            condition: { exists: true, equals: { "format" => FORMAT },
                                                         below: { DATABASE_LEASE_UNTIL => now } },
                                            timeout: timeout)
    end

    # The lease's time starts again, only while it is still holder's with
    # token: no one has taken it since, even if its time passed. Returns
    # the app.
    def renew_database_lease(app_id, holder, token, seconds, timeout: nil)
      update_app(app_id, set: { DATABASE_LEASE_UNTIL => @clock.call.to_i + seconds }, condition: lease_held(holder, token),
                         timeout: timeout)
    end

    def release_database_lease(app_id, holder, timeout: nil)
      update_app(app_id, remove: [DATABASE_LEASE, DATABASE_LEASE_UNTIL], condition: { equals: { DATABASE_LEASE => holder } },
                         timeout: timeout)
    rescue ConditionFailed
      nil
    end

    # grant_id makes the login or the database (resource, MAKERS):
    # written by the holder that found it not there, before its first
    # statement that makes it, over whatever was recorded, which named
    # nothing that is there.
    def record_database_maker(app_id, holder, token, resource, grant_id)
      update_app(app_id, set: { MAKERS.fetch(resource) => grant_id }, condition: lease_held(holder, token))
    end

    # The login or the database grant_id made was dropped. With the
    # database goes what was recorded of its size cap: the next one is
    # made empty.
    def clear_database_maker(app_id, holder, token, resource, grant_id)
      condition = lease_held(holder, token)
      condition[:equals][MAKERS.fetch(resource)] = grant_id
      update_app(app_id, remove: [MAKERS.fetch(resource)], set: resource == :database ? { "database_full" => false } : {},
                         condition: condition)
    end

    # The mark of a CREATE DATABASE that may still land
    # (DATABASE_MAKING_UNTIL): set to until_time, or removed with nil,
    # only while the lease is holder's with token.
    def mark_database_making(app_id, holder, token, until_time)
      update_app(app_id, set: until_time ? { DATABASE_MAKING_UNTIL => until_time } : {},
                         remove: until_time ? [] : [DATABASE_MAKING_UNTIL], condition: lease_held(holder, token))
    end

    # Whether the app's database is closed at the size cap (HA-12), as
    # last carried out in full: written only under the lease, after the
    # statements that closed or opened it (Jobs#limit_under_lease,
    # Deployer#step_database). Never proof of what the cluster holds:
    # every decision reads the login's connection limit too.
    def record_database_full(app_id, holder, token, full)
      update_app(app_id, set: { "database_full" => full }, condition: lease_held(holder, token))
    end

    # The Waive of grant_id is about to drop the database or login its
    # grant made: its mark (WAIVE_DROPPING), written only while holder
    # holds the lease with token, the app has never been live and its
    # newest grant is still the one the decision read. False, with nothing
    # written, when the app went live or got a newer grant meanwhile: the
    # Waive then drops nothing. ConditionFailed when the lease is lost.
    def mark_waive_dropping(app_id, holder, token, grant_id, latest_grant_id)
      condition = lease_held(holder, token)
      condition[:equals].merge!(LIVE_BEFORE => nil, "latest_grant_id" => latest_grant_id)
      update_app(app_id, set: { WAIVE_DROPPING => grant_id }, condition: condition)
      true
    rescue ConditionFailed
      app = self.app(app_id)
      raise unless app && app[DATABASE_LEASE] == holder && app[DATABASE_FENCE] == token
      false
    end

    # A holder of the lease that is not that Waive removes a mark a Waive
    # left when it stopped: no drop is under way while another holds the
    # lease, and the Waive decides again when it runs again.
    def clear_waive_dropping(app_id, holder, token)
      update_app(app_id, remove: [WAIVE_DROPPING], condition: lease_held(holder, token))
    end

    # A Waive's removal is done: one transaction, so nothing is left to
    # hand over. On a web app it is written only while holder still holds
    # the app's database lease with token (the Waive saw, under the lease,
    # that no worker of its grant can make anything more), and it removes
    # the Waive's mark (WAIVE_DROPPING). as_read: the app as the caller
    # read it; the write holds only while no other removal's last write
    # came since (REMOVALS_ENDED, which each adds one to), so two
    # removals that end together never both decide from the other
    # unfinished. take: when this removal takes the whole app, the app is
    # marked removing in the same transaction, only while it is
    # otherwise as read too (removal_mark),
    # which is the recorded obligation to remove the whole app; the
    # caller then carries it out, and so does a redelivery or the hourly
    # sweep. kept_for: the newer grant the Waive kept the database or
    # login for; the write then holds only while that grant is still the
    # app's newest and is not revoked, so nothing is recorded done with
    # them kept for a grant a newer one superseded or a Waive revoked.
    # ConditionFailed, with nothing written, otherwise.
    def finish_deploy_removal(grant_id, app_id, as_read:, holder: nil, token: nil, take: false, now: nil, kept_for: nil)
      condition = holder ? lease_held(holder, token) : { exists: true, equals: {} }
      ended = as_read[REMOVALS_ENDED]
      condition[:equals][REMOVALS_ENDED] = ended
      set = { REMOVALS_ENDED => ended.to_i + 1 }
      if take
        mark = removal_mark(as_read)
        condition[:equals].merge!(mark[:equals])
        condition[:not_in] = mark[:not_in]
        set.merge!("state" => "removing", "removal_started_at" => now)
      end
      writes = [{ update: :records, key: grant_key(grant_id), set: { "removal" => "done" }, condition: { exists: true } }]
      if kept_for
        condition[:equals]["latest_grant_id"] = kept_for
        writes << { check: :records, key: grant_key(kept_for), condition: { exists: true, not_in: { "revoked" => [true] } } }
      end
      writes << { update: :records, key: app_key(app_id), set: set, remove: holder ? [WAIVE_DROPPING] : [], condition: condition }
      @kv.write_all(writes)
    end

    # The condition of the mark that takes the whole of an app for the
    # removal of one grant's deploy, from the app as the choice read it:
    # only while what the app records of having been live (LIVE_BEFORE,
    # FIRST_LIVE_GRANT, LIVE_AGAIN) is as read, so no switch came since,
    # its state and newest grant are those, and so are the grants that
    # own, claim or made its function, login and database. A deploy that
    # went live, a grant issued or a login another grant's deploy began
    # making after the read keeps the app.
    def removal_mark(as_read)
      equals = { "state" => as_read["state"], "live_deploy_id" => as_read["live_deploy_id"],
                 "latest_grant_id" => as_read["latest_grant_id"] }
      ([LIVE_BEFORE, FIRST_LIVE_GRANT, LIVE_AGAIN] + RESOURCE_GRANTS.values + RESOURCE_CONFIRMED.values +
       RESOURCE_ATTEMPTS.values + MAKERS.values).each do |attribute|
        equals[attribute] = as_read[attribute]
      end
      { equals: equals, not_in: { "state" => %w[removed removing] } }
    end

    def lease_held(holder, token)
      { exists: true, equals: { DATABASE_LEASE => holder, DATABASE_FENCE => token } }
    end

    def update_app(app_id, set: {}, remove: [], condition: nil, timeout: nil)
      @kv.update(:records, { "pk" => "APP##{app_id}", "sk" => "APP" }, set: set, remove: remove, condition: condition,
                                                                       timeout: timeout)
    end

    # Share (ControlApi#set_share): the app and its name entry, in one
    # transaction, each only while it exists, is not removing or removed and
    # condition holds, and with
    # check_hold: only while the account is not held by an admin. Either both
    # are written or neither, so they never disagree on Share. old: the
    # name entry as read before, from which the edge is synced. Returns the
    # app as it now is; ConditionFailed (with the failed writes) or Busy
    # otherwise, with nothing written. The edge is synced as update_name
    # syncs it: a withdrawal that fails marks the entry and raises, so
    # Share off fails and its retry withdraws the site (EdgeSites).
    def write_share(app, old, app_set:, name_set:, condition:, check_hold:)
      guarded = { exists: true }.merge(condition || {})
      # Not while the app is being removed (Remover): the name entry's state
      # is then `removed`, so the same condition holds both records. Not to
      # a name the app has left (HA-28): the entry is then `renamed`, and
      # the app is written only while it still has the name read.
      guarded[:not_in] = (guarded[:not_in] || {}).merge("state" => %w[removing removed] + [RENAMED])
      named = guarded.merge(equals: (guarded[:equals] || {}).merge("name" => app["name"]))
      writes = [
        { update: :names, key: { "name" => app["name"] }, set: name_set, condition: guarded },
        { update: :records, key: app_key(app["app_id"]), set: app_set, condition: named }
      ]
      writes << { check: :records, key: account_key(app["account_id"]), condition: unheld(app["account_id"]).last } if check_hold
      @kv.write_all(writes)
      sync_edge(app["name"], old, name(app["name"])) if @edge
      app(app["app_id"])
    end

    # --- Names (HA-26) -----------------------------------------------------

    def name(name)
      @kv.get(:names, { "name" => name })
    end

    # Every write of an entry syncs the edge from the entry as it was and
    # as written (EdgeSites). The write returns the entry as it was; the
    # entry as written is that with the write applied, as the table applies
    # it, so knowing both costs no read.
    def update_name(name, set: {}, add: {}, condition: nil)
      key = { "name" => name }
      old = @kv.update(:names, key, set: set, add: add, condition: condition, returning: :old)
      entry = Store.applied(old || key, set: set, add: add)
      sync_edge(name, old, entry)
      entry
    end

    # --- Renaming (HA-28) ---------------------------------------------------

    # A name entry an app has left: it keeps its app and account, says
    # which name the app took (RENAMED_TO), when and by whom, and is never
    # given out again or answered (the router and the gate take it for no
    # app).
    RENAMED = "renamed".freeze
    RENAMED_TO = "renamed_to".freeze
    # The app's earlier names, oldest first, each with when and by whom it
    # was left ("owner" or "admin"), and how many renames it has had: at
    # most RENAME_LIMIT in its lifetime.
    PREVIOUS_NAMES = "previous_names".freeze
    RENAMES = "renames".freeze
    RENAME_LIMIT = 20
    # The last owner's rename applied (its change sequence, which the
    # Leverage API gives from Share's sequence space), and every rename's
    # retry key with the name it gave (RENAME_KEYS: the owner's sequence
    # or the admin's rename ID, the account service's), at most
    # RENAME_LIMIT, so a retry, however late, is known and held to the
    # prefix it was made with.
    RENAME_SEQUENCE = "rename_sequence".freeze
    RENAME_ID = "rename_id".freeze
    RENAME_KEYS = "rename_keys".freeze
    # The attributes of a name entry that its writers set. A rename copies
    # the entry to its new name only while each is still as read, so a
    # Share, a Make private, a Lock, a switch or a withdrawal that lands
    # first refuses it, and it is made again from the entry as it then is.
    ENTRY_FIELDS = (%w[app_id account_id account_state state stack kind target shared share_sequence admin_private
                       gate_generation] + [EdgeSites::STALE]).freeze
    # The account states in which no app is renamed.
    NOT_RENAMED_IN = %w[disabled tearing_down torn_down].freeze

    # Renames a live app (HA-28) in one transaction: the new name entry, a
    # copy of the entry as read, written only if no entry has that name;
    # the old entry retired (RENAMED), only while it is still as read; the
    # app's name, earlier names and renames, only while the app still has
    # the old name, is live with the same newest grant, is under the rename
    # limit and, with sequence, has applied no newer owner's rename; its
    # newest grant's deploy, as read, has ended (or none was started); and
    # the account and the old entry are both active. owner: the owner's rename, which an admin's
    # Make private of the app or hold of its account refuses.
    #
    # Returns the app as renamed, :busy while a deploy of the app is
    # queued or running, or raises ConditionFailed (with the failed
    # writes: 0 is the new name taken) or Busy, with nothing written. The
    # edge is synced afterwards from both entries: the new name is
    # published if it may be (a failure is logged and the site stays on
    # the router), and the old one withdrawn, which fails the call if it
    # fails, with the entry marked, so the retry withdraws it
    # (resync_rename).
    def rename!(app, entry, new_name, by:, owner:, sequence: nil, rename_id: nil, allow_brand: false)
      grant_id = app["latest_grant_id"]
      grant = grant_id && grant(grant_id)
      deploy_id = grant && grant["deploy_id"]
      deploy = deploy_id && deploy(deploy_id)
      return :busy if deploy && UNFINISHED.include?(settle_deploy(deploy)["state"])

      old_name = app["name"]
      at = Time3339.format(@clock.call)
      fresh = entry.reject { |attr, _| [EdgeSites::STALE, "name"].include?(attr) }.merge("name" => new_name)
      retire = { "state" => RENAMED, "shared" => false, RENAMED_TO => new_name, "renamed_at" => at, "renamed_by" => by }
      app_set = { "name" => new_name,
                  PREVIOUS_NAMES => (app[PREVIOUS_NAMES] || []) + [{ "name" => old_name, "renamed_at" => at, "renamed_by" => by }] }
      app_condition = { exists: true, below: { RENAMES => RENAME_LIMIT },
                        equals: { "format" => FORMAT, "name" => old_name, "state" => "live", "latest_grant_id" => grant_id } }
      if sequence
        app_set[RENAME_SEQUENCE] = sequence
        app_condition[:below][RENAME_SEQUENCE] = sequence
      end
      key = sequence ? { RENAME_SEQUENCE => sequence } : { RENAME_ID => rename_id }
      app_set[RENAME_KEYS] = (app[RENAME_KEYS] || []) + [key.compact.merge("name" => new_name)]
      app_condition[:not_in] = { "admin_private" => [true] } if owner
      writes = [
        { put: :names, item: fresh, condition: { absent: true } },
        # The entry must also hold the account's state: one Unlock has not
        # yet reached is copied locked to the new name, which Unlock, having
        # listed the old one, then never writes.
        { update: :names, key: { "name" => old_name }, set: retire,
          condition: { exists: true, equals: ENTRY_FIELDS.to_h { |attr| [attr, entry[attr]] },
                       not_in: { "account_state" => NOT_RENAMED_IN } } },
        { update: :records, key: app_key(app["app_id"]), set: app_set, add: { RENAMES => 1 }, condition: app_condition },
        { check: :records, key: account_key(app["account_id"]), condition: { not_in: { "state" => NOT_RENAMED_IN } } }
      ]
      writes << { check: :records, key: grant_key(grant_id), condition: { exists: true, equals: { "deploy_id" => deploy_id } } } if grant_id
      writes << { check: :records, key: deploy_key(deploy_id), condition: { exists: true, not_in: { "state" => UNFINISHED } } } if deploy_id
      writes << { check: :records, key: account_key(app["account_id"]), condition: unheld(app["account_id"]).last } if owner
      @kv.write_all(writes)
      # allow_brand only on an admin's rename that allowed a brand (HA-28).
      line = { "event" => "app_renamed", "app_id" => app["app_id"], "from" => old_name, "to" => new_name, "by" => by }
      @log.call(allow_brand ? line.merge("allow_brand" => true) : line)
      if @edge
        sync_edge(new_name, nil, fresh)
        sync_edge(old_name, entry, Store.applied(entry, set: retire, add: {}))
      end
      app(app["app_id"])
    end

    # A rename's retry, or a sequenced rename older than the last one
    # applied: the edge is made to match the app's name and the name it
    # last left, as their writes would, so a withdrawal that failed is made
    # now (rename!).
    def resync_rename(app)
      return unless @edge
      left = (app[PREVIOUS_NAMES] || []).last
      resync_edge(left["name"]) if left
      resync_edge(app["name"])
    end

    # An admin's change of an app and its name entry (Make private, Allow
    # Share): both in one transaction, only while the entry is the app's
    # and not one it has left, and the app still has that name, so a
    # rename that lands after the app was read refuses it, and the caller
    # reads the app again. The edge is synced from the entry as it was
    # read and as written, as update_name syncs it. Returns the entry as
    # written; ConditionFailed or Busy otherwise, with nothing written.
    def write_app_and_name(app, name_set:, app_set:, name_add: {})
      key = { "name" => app["name"] }
      old = name(app["name"])
      @kv.write_all([
                     { update: :names, key: key, set: name_set, add: name_add,
                       condition: { equals: { "app_id" => app["app_id"] }, not_in: { "state" => [RENAMED] } } },
                     { update: :records, key: app_key(app["app_id"]), set: app_set,
                       condition: { exists: true, equals: { "name" => app["name"] } } }
                   ])
      entry = Store.applied(old || key, set: name_set, add: name_add)
      sync_edge(app["name"], old, entry) if @edge
      entry
    end

    # The names of an account's apps that a change of the account (Lock,
    # Unlock, a teardown) writes: those the names' by-account index lists,
    # and each app's name now, read from its record. The index lags behind
    # writes, so a name a rename made just before may be missing from it
    # (HA-28); the records' index lists every app made before, and each
    # record is read strongly. A name an app has left is written by none of
    # them (write_account_name).
    def account_names(account_id)
      listed = names_for_account(account_id).to_h { |entry| [entry["name"], entry["app_id"]] }
      apps_for_account(account_id).each do |item|
        app = app(item["app_id"])
        listed[app["name"]] = app["app_id"] if app && app["name"]
      end
      listed
    end

    # A change of the account written to one of its names, only while the
    # name is not one an app has left. Returns the entry as written, or
    # nil when it was left.
    def write_account_name(name, set:, add: {})
      update_name(name, set: set, add: add, condition: { exists: true, not_in: { "state" => [RENAMED] } })
    rescue ConditionFailed
      nil
    end

    # The switch of a deploy (Deployer#step_switch): the route, the app's
    # live fields and the deploy's switched mark, in one transaction, only
    # while the name is the app's and not removed, the app is not being
    # removed and its newest grant is the deploy's, that grant is not
    # revoked (a Waive, Remover#remove_deploy) and the deploy has not
    # ended. Either all of it is written or none: no failure leaves the
    # route on a version the app's record does not name. replaced: the
    # deploy's previous_* fields, from the app as read; the switch holds
    # only while the app is still live on the deploy read (live_deploy_id),
    # so what the deploy records as replaced is what it replaced. The edge
    # is synced afterwards. Returns the deploy as switched; ConditionFailed
    # otherwise.
    #
    # deadline: the time after which the switch must not begin
    # (Deployer::DEADLINE). It is checked before each call, and the
    # transaction waits no longer than the time left: PastDeadline, with
    # nothing written, when none is left. A transaction that DynamoDB
    # answers after its timeout may still have been written; the deploy
    # then fails with the switch made, as any failure after it does.
    def switch!(deploy, app_name, route:, app_set:, replaced: {}, live_deploy_id: nil, deadline: nil)
      app_id = deploy["app_id"]
      time_left(deadline)
      old = name(app_name)
      @kv.write_all([
                     { update: :names, key: { "name" => app_name }, set: route,
                       condition: { equals: { "app_id" => app_id }, not_in: { "state" => ["removed", RENAMED] } } },
                     { update: :records, key: app_key(app_id), set: app_set.merge(LIVE_BEFORE => true), remove: [WITHDRAWN_BY],
                       condition: { exists: true,
                                    equals: { "name" => app_name, "latest_grant_id" => deploy["grant_id"],
                                              "live_deploy_id" => live_deploy_id, WAIVE_DROPPING => nil },
                                    not_in: { "state" => %w[removing removed] } } },
                     { update: :records, key: deploy_key(deploy["deploy_id"]), set: replaced.merge("switched" => true),
                       condition: { exists: true, equals: { "switched" => nil }, not_in: { "state" => %w[succeeded failed] } } },
                     { check: :records, key: grant_key(deploy["grant_id"]), condition: { exists: true, not_in: { "revoked" => [true] } } }
                   ], timeout: time_left(deadline))
      sync_written(app_name, old)
      deploy.merge(replaced, "switched" => true)
    rescue PastDeadline
      raise
    rescue StandardError
      # Refused, or no answer (a timeout or a lost connection), after
      # which the transaction may have committed. The deploy is read back;
      # when its switched mark is there, the switch happened (this call's,
      # or an earlier one of the deploy: the mark is written only once,
      # so what it replaced is never overwritten), and the edge is mended
      # from the name entry as it is now. Otherwise the error stands.
      read = deploy(deploy["deploy_id"])
      raise unless read && read["switched"]
      resync_edge(app_name)
      read
    end

    # The shortest time a call is started with (the adapter's own floor,
    # AwsAdapters::Dynamo::SHORTEST_TIMEOUT).
    SHORTEST_CALL = 0.01

    # Seconds left before deadline, or nil with none; PastDeadline when
    # too little is left to start a call.
    def time_left(deadline)
      return nil unless deadline
      left = deadline - @clock.call
      raise PastDeadline, "the deadline has passed" if left < SHORTEST_CALL
      left
    end

    # A Waive of the deploy that answers (Remover#restore_previous!), or a
    # repair of one found running another image
    # (Deployer#repair_wrong_image!): the route and the app's live fields
    # go back to what the deploy replaced, previous being the deploy that
    # made it (Deployer.restorable_previous), in one transaction, only
    # while the app is live on this deploy, what it replaced has not been
    # deleted since (previous_retired, Deployer#clean_up!), the previous
    # deploy was never found running another image and its grant is not
    # revoked (a Waive of it, whose removal deletes its version). The live
    # deploy is always previous's own ID, never a null: the next switch
    # asks for the app's live deploy as read. The edge is synced
    # afterwards. ConditionFailed otherwise.
    #
    # A record written before previous_deployed_at and previous_manifest
    # were kept names neither: the manifest is then previous's grant's,
    # the one that deploy ran, and the deploy time, which nothing else
    # recorded, is left absent, unknown (hosting-api.md, The app object).
    #
    # withdrawn: the deploy's repair withdrew its route first
    # (Deployer#repair_wrong_image!), so the version goes back only while
    # the app is still reserved, with no live deploy, from that withdrawal
    # (WITHDRAWN_BY): a deploy that switched since is never undone.
    def restore!(app, deploy, previous, withdrawn: false)
      app_id = app["app_id"]
      static = !deploy["previous_site_prefix"].nil?
      route = { "state" => "live", "kind" => static ? "static" : "function",
                "target" => static ? deploy["previous_site_prefix"] : deploy["previous_version"] }
      manifest = deploy["previous_manifest"] || grant(previous["grant_id"])&.fetch("manifest", nil)
      live = { "live_version" => deploy["previous_version"], "live_site_prefix" => deploy["previous_site_prefix"],
               "live_digest" => deploy["previous_digest"], "deployed_at" => deploy["previous_deployed_at"],
               "manifest" => manifest }
      from = if withdrawn
               { "state" => "reserved", WITHDRAWN_BY => deploy["deploy_id"], "live_deploy_id" => nil }
             else
               { "state" => "live", "live_deploy_id" => deploy["deploy_id"] }
             end
      old = name(app["name"])
      @kv.write_all([
                     { update: :names, key: { "name" => app["name"] }, set: route,
                       condition: { equals: { "app_id" => app_id, "state" => from["state"] } } },
                     { update: :records, key: app_key(app_id),
                       set: live.compact.merge("state" => "live", "live_deploy_id" => previous.fetch("deploy_id")),
                       remove: live.select { |_, value| value.nil? }.keys + [WITHDRAWN_BY],
                       condition: { equals: from.merge("name" => app["name"]) } },
                     { check: :records, key: deploy_key(deploy["deploy_id"]), condition: { not_in: { "previous_retired" => [true] } } },
                     { check: :records, key: deploy_key(previous["deploy_id"]),
                       condition: { exists: true, not_in: { "wrong_image" => [true] } } },
                     { check: :records, key: grant_key(previous["grant_id"]), condition: { exists: true, not_in: { "revoked" => [true] } } }
                   ])
      sync_written(app["name"], old)
    end

    # A Waive's removal marks the live deploy's replaced version as being
    # deleted (previous_retired) only while the app is still live on that
    # deploy, as it read it, in one transaction: a restore that put the
    # waived version back after its read refuses the mark, and the removal
    # deletes nothing (Remover#run_deploy_removal). ConditionFailed
    # otherwise.
    def retire_previous!(app_id, live_deploy_id)
      @kv.update_checked(:records, deploy_key(live_deploy_id), set: { "previous_retired" => true }, condition: { exists: true },
                                                               checks: [[:records, app_key(app_id),
                                                                         { equals: { "state" => "live", "live_deploy_id" => live_deploy_id } }]])
    end

    # A deploy found, after its switch, to serve a version that runs
    # another image, with no verified version to put back
    # (Deployer#stop_serving_wrong_image!): the route is withdrawn and the
    # app goes back to reserved with no live fields, in one transaction,
    # only while the app is live on this deploy, so a later deploy's switch
    # is never undone. The router then answers the name as no app (HA-7:
    # nothing but an approved digest runs). ConditionFailed otherwise.
    #
    # The app keeps LIVE_BEFORE, which the deploy's switch wrote: it has
    # been live, so a Waive stays scoped to its deploy (HA-11;
    # Remover#remove_deploy).
    #
    # The app records the withdrawn deploy (WITHDRAWN_BY), so that its
    # repair may put the version before it back afterwards (restore! with
    # withdrawn). mark: fields of the deploy written in the same
    # transaction (Deployer#record_and_withdraw!, which records the
    # mismatch with the withdrawal).
    def withdraw_route!(app, deploy, mark: nil)
      old = name(app["name"])
      set = { "state" => "reserved", WITHDRAWN_BY => deploy["deploy_id"] }
      writes = [
        { update: :names, key: { "name" => app["name"] }, set: { "state" => "reserved" },
          condition: { equals: { "app_id" => app["app_id"], "state" => "live" } } },
        # Removed, not set to null: a null attribute still exists, and the
        # next switch asks for no live deploy with attribute_not_exists
        # (AwsAdapters::Dynamo).
        { update: :records, key: app_key(app["app_id"]), set: set,
          remove: %w[live_version live_site_prefix live_digest live_deploy_id deployed_at],
          condition: { equals: { "state" => "live", "live_deploy_id" => deploy["deploy_id"], "name" => app["name"] } } }
      ]
      writes << { update: :records, key: deploy_key(deploy["deploy_id"]), set: mark, condition: { exists: true } } if mark
      @kv.write_all(writes)
      sync_written(app["name"], old)
    end

    # Makes the edge match the entry as it is now, as a write of it would.
    # held: the edge may hold the name whatever the entry says (the hourly
    # mend found it there), so a name not to be published is withdrawn,
    # and one with no entry at all is deleted. Returns the sync's outcome
    # (EdgeSites.sync).
    def resync_edge(name, held: false)
      return unless @edge
      entry = name(name)
      if entry.nil?
        return unless held
        @edge.invalidate
        @edge.delete(name)
        return :withdrawn
      end
      sync_edge(name, held ? { "name" => name, EdgeSites::STALE => true } : entry, entry)
    end

    # An update's SET and ADD on an item, as DynamoDB applies them: ADD to
    # a missing number starts from 0.
    def self.applied(item, set:, add:)
      result = item.merge(set)
      add.each { |attr, n| result[attr] = (result[attr] || 0) + n }
      result
    end

    # Sets or clears EdgeSites::STALE, with no sync of its own.
    def mark_edge_stale(name, on)
      change = on ? { set: { EdgeSites::STALE => true } } : { remove: [EdgeSites::STALE] }
      @kv.update(:names, { "name" => name }, **change, condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    def names_for_account(account_id)
      @kv.query(:names, index: "by-account", key: { "account_id" => account_id })
    end

    # The hourly mend of the edge from the whole name table; each name it
    # finds amiss is mended from its entry as it is then.
    def reconcile_edge
      @edge && EdgeSites.reconcile(@edge, @kv.scan(:names), resync: ->(name) { resync_edge(name, held: true) })
    end

    # --- The budget's stop (gate 1, HA-13) ---------------------------------

    # Written by the budget's stop and removed only by the owner (infra
    # README, Budget stop): while it is there the control API refuses new
    # apps and new deploys. Live apps keep serving.
    def stop_new_apps!
      @kv.put(:records, STOP.merge("stopped" => true))
    end

    def new_apps_stopped?
      !@kv.get(:records, STOP).nil?
    end

    # --- Grants and deploys ------------------------------------------------

    def put_grant(grant)
      @kv.put(:records, grant.merge("pk" => "GRANT##{grant["grant_id"]}", "sk" => "GRANT"))
    end

    def update_grant(grant_id, set:, condition: {})
      @kv.update(:records, grant_key(grant_id), set: set, condition: { exists: true }.merge(condition))
    end

    # A Waive's first write: the grant's deploy may no longer switch
    # (switch!) or store a receipt (succeed_deploy), and its image may go
    # (Images).
    # without_deploy: only while the grant has no deploy (a Waive that read
    # none); ConditionFailed otherwise.
    def revoke_grant(grant_id, without_deploy: false)
      update_grant(grant_id, set: { "revoked" => true }, condition: without_deploy ? { equals: { "deploy_id" => nil } } : {})
    end

    # A Waive's revocation of a grant with a deploy, written only while the
    # grant, its deploy and the app are as the snapshot its choice was made
    # from read them (Remover#decide_waive): the grant neither revoked nor
    # further on in its removal, the deploy's record of what it replaced
    # unchanged, and the app in the same state, live on the same deploy.
    # ConditionFailed otherwise.
    def revoke_grant_as_read(grant, deploy, app)
      writes = [{ update: :records, key: grant_key(grant["grant_id"]), set: { "revoked" => true },
                  condition: { exists: true, equals: { "revoked" => grant["revoked"], "removal" => grant["removal"] } } },
                { check: :records, key: app_key(app["app_id"]),
                  condition: { exists: true, equals: { "format" => FORMAT, "state" => app["state"] }
                                               .merge(app["live_deploy_id"] ? app.slice("live_deploy_id") : {}) } }]
      # previous_retired, the one field of the choice a deploy gains after
      # it went live, is written only as true: absent (nil) is its other
      # value. An app with no live deploy is checked by its state, which
      # changes when it goes live.
      if deploy
        writes << { check: :records, key: deploy_key(deploy["deploy_id"]),
                    condition: { exists: true, equals: { "previous_retired" => deploy["previous_retired"] } } }
      end
      @kv.write_all(writes)
    end

    # Grants whose Waive's removal is running, for the hourly sweep.
    def running_deploy_removals
      workable_rows.first.select { |item| item["sk"] == "GRANT" && item["removal"] == "running" }
    end

    # A newer grant supersedes every earlier one of the app, in one
    # transaction with checks that the app is not being removed, its
    # account may deploy, and no deletion of the digest's image may still
    # land (Images). Returns the app; ConditionFailed otherwise, whose
    # failed indexes say which: 0 the app, 1 the image, 2 the account.
    # web: a web app's grant also needs the app to hold its web app place,
    # so a grant and the hourly mend's release of an abandoned place
    # (reconcile_web_places, which needs no grant) never both land.
    def take_latest_grant(app_id, grant_id, digest, account_id, web: false)
      app_condition = { exists: true, not_in: { "state" => %w[removing removed] } }
      app_condition[:equals] = { "web_place" => true } if web
      @kv.write_all([
                     { update: :records, key: app_key(app_id), set: { "latest_grant_id" => grant_id },
                       condition: app_condition },
                     { check: :records, key: image_key(app_id, digest), condition: { below: { "deleting_until" => @clock.call.to_i } } },
                     { check: :records, key: account_key(account_id),
                       condition: { not_in: { "state" => %w[disabled tearing_down torn_down] } } }
                   ])
      app(app_id)
    end

    # --- Images being deleted (Images) ---------------------------------------

    # A mark lasts as long as the longest function that deletes an image
    # may still be running (the deploy and teardown workers' 900 seconds,
    # service.yaml) and the clocks of two functions: a deletion whose
    # function stopped can no longer land once its mark has expired.
    IMAGE_DELETE_SECONDS = 960

    # Marks the app's digest as being deleted by owner, only while no
    # other deletion holds the mark, the app's newest grant is
    # latest_grant_id, its live deploy is live_deploy_id, the deploy whose
    # repair withdrew its route is withdrawn_by (nil for none: the caller
    # read what either could put back, Images.restorable_digests) and the
    # app is not live on the digest, in one transaction; ConditionFailed
    # otherwise.
    def begin_image_delete(app_id, digest, latest_grant_id, owner, live_deploy_id: nil, withdrawn_by: nil)
      now = @clock.call.to_i
      @kv.update_checked(:records, image_key(app_id, digest),
                         set: { "deleting_until" => now + IMAGE_DELETE_SECONDS, "owner" => owner },
                         condition: { below: { "deleting_until" => now } },
                         checks: [[:records, app_key(app_id), { exists: true, equals: { "latest_grant_id" => latest_grant_id,
                                                                                         "live_deploy_id" => live_deploy_id,
                                                                                         WITHDRAWN_BY => withdrawn_by },
                                                                not_in: { "live_digest" => [digest] } }]])
    end

    # Whether another deletion of the digest holds its mark now.
    def image_delete_busy?(app_id, digest)
      @kv.get(:records, image_key(app_id, digest)).to_h["deleting_until"].to_i > @clock.call.to_i
    end

    # Ends owner's mark once its deletion has been answered; another
    # owner's mark is left alone.
    def end_image_delete(app_id, digest, owner)
      @kv.update(:records, image_key(app_id, digest), set: { "deleting_until" => 0 },
                                                      condition: { equals: { "owner" => owner } })
    rescue ConditionFailed
      nil
    end

    def grant(grant_id)
      @kv.get(:records, grant_key(grant_id))
    end

    # The grant, its deploy and their app as of one moment
    # (TransactGetItems), for a Waive that decides from all three
    # (Remover#remove_deploy). Busy when a transaction was writing one of
    # them; an app record of another format is refused.
    def waive_snapshot(grant_id, deploy_id, app_id)
      grant, deploy, app = @kv.get_all([[:records, grant_key(grant_id)], [:records, deploy_key(deploy_id)],
                                        [:records, app_key(app_id)]])
      [grant, deploy, Store.supported!(app)]
    end

    # One deploy per grant: the grant takes the deploy's ID only if it has
    # none, and the deploy is written in the same transaction, so a grant
    # never names a deploy that is not there. The same transaction checks
    # that the app is neither being removed nor removed and that the grant
    # is still its latest, so a Waive that took the whole app, or a newer
    # grant, between the start's checks and this write leaves the grant
    # unbound. Returns the deploy the grant is bound to; otherwise
    # :app_removed when removal won, and nil when a Waive revoked the grant
    # before it had one (a revoked grant takes no deploy:
    # Remover#remove_deploy revokes a grant with none only while it still
    # has none) or another grant replaced it. Grants carry no expiry: a
    # Waive names the grant, however long after its issuance
    # (hosting-api.md, Remove app).
    def bind_deploy(grant_id, deploy)
      app_id = deploy["app_id"]
      @kv.write_all([
                      { update: :records, key: grant_key(grant_id), set: { "deploy_id" => deploy["deploy_id"] },
                        condition: { exists: true, equals: { "deploy_id" => nil, "revoked" => nil } } },
                      { put: :records, item: deploy.merge(deploy_key(deploy["deploy_id"])),
                        condition: { absent: true } },
                      { check: :records, key: app_key(app_id),
                        condition: WORKED_ON.merge(equals: WORKED_ON[:equals].merge("latest_grant_id" => grant_id)) }
                    ])
      deploy
    rescue ConditionFailed
      grant_now, app = @kv.get_all([[:records, grant_key(grant_id)], [:records, app_key(app_id)]])
      bound = grant_now && grant_now["deploy_id"]
      return deploy(bound) if bound
      return :app_removed if app.nil? || %w[removing removed].include?(app["state"])

      nil
    end

    # A deploy that is queued or running, and whose step started more than
    # this long ago, has no worker: no deploy worker runs longer than its
    # 900-second timeout (service.yaml), each step stamps step_started_at,
    # and 60 seconds cover the clocks of two functions. settle_deploy fails
    # such a deploy, for a read the caller may make and for the hourly
    # sweep (Jobs#sweep), so it ends whether or not anyone reads it, and a
    # late worker (a retry, or an event Lambda held back) does nothing.
    DEPLOY_STALE_SECONDS = 960
    UNFINISHED = %w[queued running].freeze

    # The deploy as stored: a read never changes it.
    def deploy(deploy_id)
      @kv.get(:records, deploy_key(deploy_id))
    end

    # The deploy, failed first if it has no worker left. Only for a caller
    # that may see it: its account's own read, or the sweep.
    def settle_deploy(deploy)
      stale?(deploy) ? fail_stale(deploy) : deploy
    end

    # Every deploy record of an app this release may work on, for the
    # hourly sweep.
    def all_deploys
      workable_rows.first.select { |item| item["sk"] == "DEPLOY" }
    end

    # condition: in the store's condition language; the deploy worker's
    # writes of a step hold only while the deploy has not finished.
    # The claim of a deploy's publication (Deployer#record_version): the
    # deploy's update, only while its grant is there and not revoked, in
    # one write. A Waive that read the grant before a start bound it
    # revokes the grant without failing the deploy; no version is
    # published after that.
    def claim_publication(deploy, set:, condition:)
      @kv.update_checked(:records, deploy_key(deploy["deploy_id"]), set: set, condition: condition,
                                                                    checks: [[:records, grant_key(deploy["grant_id"]),
                                                                              { exists: true, not_in: { "revoked" => [true] } }]])
    end

    def update_deploy(deploy_id, set: {}, remove: [], condition: nil)
      @kv.update(:records, deploy_key(deploy_id), set: set, remove: remove, condition: condition)
    end

    # Ends a deploy as succeeded, with its receipt, only while it has not
    # failed, its app is still live on this deploy, its account may still
    # deploy and its grant was not revoked, in one transaction: a
    # take-down, a teardown, a lock, a newer deploy or a Waive that got
    # there first leaves the deploy without a receipt (ConditionFailed). Returns what was written, with no read
    # after it that could fail a deploy that has succeeded.
    def succeed_deploy(deploy, set:)
      live_on_it = { equals: { "state" => "live", "live_deploy_id" => deploy["deploy_id"] } }
      may_deploy = { not_in: { "state" => %w[disabled tearing_down torn_down] } }
      @kv.update_checked(:records, { "pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY" },
                         set: set, condition: { exists: true, not_in: { "state" => %w[failed] } },
                         checks: [[:records, app_key(deploy["app_id"]), live_on_it],
                                  [:records, account_key(deploy["account_id"]), may_deploy],
                                  [:records, grant_key(deploy["grant_id"]), { not_in: { "revoked" => [true] } }]])
      deploy.merge(set)
    end

    # Ends a deploy as failed unless it has already ended, so a stored
    # receipt is never left on a failed deploy. Returns the deploy as it is
    # stored.
    #
    # unswitched: only while the deploy has not switched, for a failure of
    # a deploy its worker last read unswitched: a switch whose answer was
    # lost may have committed since (Deployer#settle_failure).
    def fail_deploy(deploy_id, set:, unswitched: false)
      condition = { not_in: { "state" => %w[succeeded failed] } }
      condition[:equals] = { "switched" => nil } if unswitched
      @kv.update(:records, { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" }, set: set, condition: condition)
    rescue ConditionFailed
      deploy(deploy_id)
    end

    # --- Site unpacks in flight (HA-24) ------------------------------------

    # One record per request to the site unpacker, which may be writing
    # files, kept beside the app (the same partition), with the time by
    # which that unpacker has certainly ended. It is written only while the
    # app is not being removed, in one transaction with that check: a
    # removal marks the app first and reads these records afterwards, so it
    # sees every unpacker that was ever started for the app
    # (Remover#clear_site). `request` tells two requests of one deploy
    # apart (the deploy worker delivered twice): each has its own record,
    # and the answer to one never ends the other's. Returns the record's ID.
    #
    # The same transaction checks that the deploy has not ended and its
    # grant is not revoked: a Waive revokes the grant and fails the deploy
    # before its removal reads these records (Remover#run_deploy_removal),
    # so no unpack it does not see can begin after it.
    def begin_unpack(app_id, deploy_id, grant_id, ends_by, request)
      wanted = { exists: true, not_in: { "state" => %w[removing removed] } }
      unpack_id = "#{deploy_id}##{request}"
      @kv.update_checked(:records, unpack_key(app_id, unpack_id),
                         set: { "unpack_id" => unpack_id, "deploy_id" => deploy_id, "until" => ends_by },
                         checks: [[:records, app_key(app_id), wanted],
                                  [:records, deploy_key(deploy_id), { not_in: { "state" => %w[succeeded failed] } }],
                                  [:records, grant_key(grant_id), { not_in: { "revoked" => [true] } }]])
      unpack_id
    end

    # A nearer end for an unpack already recorded; never makes a record.
    def shorten_unpack(app_id, unpack_id, ends_by)
      @kv.update(:records, unpack_key(app_id, unpack_id), set: { "until" => ends_by }, condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    def end_unpack(app_id, unpack_id)
      @kv.delete(:records, unpack_key(app_id, unpack_id))
    end

    # A strongly consistent read of the table itself: a removal that read
    # an earlier state could miss a record written just before its mark
    # and end while that unpacker writes.
    def unpacks(app_id)
      @kv.query(:records, index: nil, key: { "pk" => "APP##{app_id}" }, consistent: true)
         .select { |item| item["sk"].start_with?("UNPACK#") }
    end

    # --- Repositories being made (HA-24) ----------------------------------

    # A push grant's making of the app's image repository, recorded as the
    # unpacks are: written only while the app is not being removed, in one
    # transaction with that check, with the time by which the call that
    # makes it has certainly ended. A removal marks the app first, reads
    # these records afterwards, and deletes the repository once more after
    # every one has ended (Remover#clear_repository).
    def begin_repository_use(app_id, use_id, ends_by)
      @kv.update_checked(:records, repository_key(app_id, use_id), set: { "use_id" => use_id, "until" => ends_by },
                                                                  checks: [[:records, app_key(app_id),
                                                                            { exists: true, not_in: { "state" => %w[removing removed] } }]])
    end

    # Ends a use with an update, not a delete: the control function's role
    # may not delete items (roles.yaml). An ended use has ended now, and
    # the table's TTL removes it a day later.
    def end_repository_use(app_id, use_id)
      now = @clock.call
      @kv.update(:records, repository_key(app_id, use_id), set: { "until" => Time3339.format(now), "ttl" => now.to_i + 86_400 },
                                                           condition: { exists: true })
    rescue ConditionFailed
      nil
    end

    # Strongly consistent, as unpacks.
    def repository_uses(app_id)
      @kv.query(:records, index: nil, key: { "pk" => "APP##{app_id}" }, consistent: true)
         .select { |item| item["sk"].start_with?("REPO#") }
    end

    # --- Figures (HA-20) ---------------------------------------------------

    # One day's figures of an app, written only while the app is still
    # live or reserved, in this release's format, in one transaction: a
    # removal marks the app removing before it deletes its figures
    # (Remover#run), so a write that comes after the deletion is refused
    # rather than bringing them back (HA-20). Returns whether it was
    # written.
    def put_day(app_id, day, counts)
      @kv.write_all([{ put: :figures, item: counts.merge("app_id" => app_id, "day" => day) },
                     { check: :records, key: app_key(app_id), condition: WORKED_ON }])
      true
    rescue ConditionFailed
      false
    end

    # The last UTC date every app's views were folded from a whole read of
    # (Jobs#figures), nil before the first such fold.
    def figures_folded_through
      @kv.get(:records, FIGURES_FOLDED)&.fetch("through", nil)
    end

    def record_figures_folded(through)
      @kv.put(:records, FIGURES_FOLDED.merge("through" => through))
    end

    # consistent: a strongly consistent read of the base table, which
    # sees every day written before it.
    def days(app_id, consistent: false)
      @kv.query(:figures, index: nil, key: { "app_id" => app_id }, consistent: consistent).sort_by { |item| item["day"] }
    end

    # Every day of a removed app, read consistently: a day written just
    # before the app was marked removing is among them, and none can be
    # written after (put_day).
    def delete_figures(app_id)
      days(app_id, consistent: true).each { |item| @kv.delete(:figures, { "app_id" => app_id, "day" => item["day"] }) }
    end

    # --- The database guard's clocks (Jobs#guard_path) --------------------

    # App code the hosting service runs itself, outside the router: a
    # deploy's migrate and health check events and the weekly warm invoke.
    def record_app_activity(time)
      @kv.put(:records, APP_ACTIVITY.merge("at" => time.to_i))
    end

    def app_activity_at
      at = @kv.get(:records, APP_ACTIVITY)&.fetch("at", nil)
      at && Time.at(Integer(at)).utc
    end

    def record_guard_sent(time)
      @kv.put(:records, GUARD_SENT.merge("at" => time.to_i))
    end

    def guard_sent_at
      at = @kv.get(:records, GUARD_SENT)&.fetch("at", nil)
      at && Time.at(Integer(at)).utc
    end

    # --- The weekly visitor salt -------------------------------------------

    def salt(week)
      @kv.get(:records, { "pk" => "SALT", "sk" => week })
    end

    def put_salt(week, value, ttl)
      @kv.put(:records, { "pk" => "SALT", "sk" => week, "salt" => value, "ttl" => ttl }, condition: { absent: true })
    rescue ConditionFailed
      nil
    end

    private

    # Syncs the edge from a name entry as it was before a transaction and
    # as it is now. The transaction has been written, so a failure here is
    # logged and left to the next sync or the hourly mend: a withdrawal
    # that fails has marked the entry (EdgeSites).
    def sync_written(name, old)
      return unless @edge
      sync_edge(name, old, @kv.get(:names, { "name" => name }))
    rescue StandardError => e
      @log.call({ "event" => "edge_publish_failed", "name" => name, "error" => e.class.name })
    end

    # Makes the edge match a name entry, from its versions before (old)
    # and now (entry); every write is fenced by a read of the entry
    # (EdgeSites).
    def sync_edge(name, old, entry)
      key = { "name" => name }
      EdgeSites.sync(@edge, old, entry, reread: -> { @kv.get(:names, key) }, mark: ->(on) { mark_edge_stale(name, on) },
                                        log: @log)
    end

    def grant_key(grant_id)
      { "pk" => "GRANT##{grant_id}", "sk" => "GRANT" }
    end

    def repository_key(app_id, use_id)
      { "pk" => "APP##{app_id}", "sk" => "REPO##{use_id}" }
    end

    def deploy_key(deploy_id)
      { "pk" => "DEPLOY##{deploy_id}", "sk" => "DEPLOY" }
    end

    def stale?(deploy)
      deploy && UNFINISHED.include?(deploy["state"]) && deploy["step_started_at"] &&
        @clock.call - Time.iso8601(deploy["step_started_at"]) > DEPLOY_STALE_SECONDS
    end

    # Only if the deploy is still as it was read: a worker that stamped a
    # step since keeps it.
    def fail_stale(deploy)
      @log.call({ "event" => "deploy_stale", "deploy_id" => deploy["deploy_id"], "step" => deploy["step"] })
      update_deploy(deploy["deploy_id"], set: {
                      "state" => "failed", "failure" => { "code" => "internal", "message" => "the deploy stopped without finishing" },
                      "finished_at" => Time3339.format(@clock.call)
                    }, condition: { equals: deploy.slice("state", "step", "step_started_at") })
    rescue ConditionFailed
      @kv.get(:records, deploy_key(deploy["deploy_id"]))
    end

    # The account's place: one more, only under the limit and while the
    # account may take one.
    def place_write(account_id, limit)
      { key: account_key(account_id), set: { "account_id" => account_id }, add: { "places" => 1 },
        condition: { below: { "places" => limit }, not_in: { "state" => %w[disabled tearing_down torn_down] } } }
    end

    def account_key(account_id)
      { "pk" => "ACCOUNT##{account_id}", "sk" => "ACCOUNT" }
    end

    def app_key(app_id)
      { "pk" => "APP##{app_id}", "sk" => "APP" }
    end

    def image_key(app_id, digest)
      { "pk" => "APP##{app_id}", "sk" => "IMAGE##{digest}" }
    end

    def unpack_key(app_id, unpack_id)
      { "pk" => "APP##{app_id}", "sk" => "UNPACK##{unpack_id}" }
    end

    def task_key(account_id, workspace_id, task_id)
      { "pk" => "TASK##{account_id}##{workspace_id}##{task_id}", "sk" => "TASK" }
    end
  end
end
