module Hosting
  # The scheduled jobs: the weekly warm invoke, the daily wake of the
  # database, the hourly figures, the minute's database guard and the
  # weekly visitor salt (ADR 0030, Waking and warm invokes, Database and
  # Figures; HA-12, HA-17, HA-20).
  class Jobs
    SALT_DAYS = 8
    # The hourly figures read back at most this many UTC dates before
    # today, each whole: the earliest line read is less than 14 days old,
    # all of it inside the router log group's 14 days (data.yaml,
    # RouterLog RetentionInDays). A date older than that which no fold
    # read whole keeps the count last written for it.
    FIGURE_REACH_DAYS = 13
    # The guard's passes in one invocation, the pause between them and the
    # seconds it may spend, within its function's 55-second timeout.
    GUARD_PASSES = 4
    GUARD_PAUSE = 14
    GUARD_BUDGET = 45
    # The most the timeouts statement is given (reassert_timeouts): what
    # the four passes 14 seconds apart leave of GUARD_BUDGET. The first
    # pass's earlier work takes time too, so a reset that runs to this
    # limit can cost the run's last pass; the next run then comes sooner.
    # No run skips ending sessions: every run makes its first pass.
    TIMEOUTS_SECONDS = GUARD_BUDGET - (GUARD_PAUSE * (GUARD_PASSES - 1))
    # Every statement the guard sends counts as activity, so a guard that
    # ran whenever the cluster was awake kept it from ever pausing. It
    # touches the database only when an app may have a session there,
    # decided without a statement (guard_path):
    # - App code ran in the last GUARD_ACTIVE_SECONDS: the router was
    #   invoked (CloudWatch), or the hosting service ran the app itself, a
    #   deploy's migrate or health check event or the weekly warm invoke
    #   (Store#app_activity_at). An app's idle session ends after 60
    #   seconds and its statements after 25 unless it turned them off; the
    #   rest is CloudWatch's delay in publishing the invocations.
    # - Once app code has been quiet for GUARD_DRAIN_SECONDS, the cluster
    #   held a connection in each minute of the last GUARD_HELD_SECONDS
    #   (a session the app kept open, or a statement it let run on),
    #   counting only minutes from GUARD_LINGER_SECONDS after the guard
    #   last sent statements: the cluster has been seen holding a
    #   connection about four minutes after its last work (2 December
    #   2026), and the guard's own connection must not keep it running.
    #   So on this path it runs at most once in about 7 minutes, and
    #   leaves the cluster more than its 300 idle seconds in between.
    # A minute with no CloudWatch datapoint counts as quiet.
    GUARD_ACTIVE_SECONDS = 180
    GUARD_DRAIN_SECONDS = 720
    GUARD_HELD_SECONDS = 180
    GUARD_LINGER_SECONDS = 300

    # The ISO week a visitor key's salt belongs to.
    def self.week(time)
      time.utc.strftime("%G-W%V")
    end

    def initialize(deps)
      @deps = deps
      @store = deps.store
    end

    # The daily wake's wait for a resume (Handlers.wake_deps): longer than
    # the longest resume seen, 113 seconds after about 30 hours paused (5
    # December 2026), and inside its function's 180-second timeout
    # (service.yaml, WakeDatabase).
    WAKE_WAIT = 150

    # ADR 0030, Waking and warm invokes: a cluster paused more than 24
    # hours can fall into a deeper sleep, and the spike's wake after one
    # missed the 30-second bar (about 75 seconds after 24.1 hours, 3
    # December 2026), so the hosting service connects to the cluster once a
    # day. A pause then lasts less than a day. One statement, sent whether
    # the cluster is awake or not, waited for and timed. It records no app
    # activity, so the guard takes no app_requests path for it; the guard
    # may still take connections_held a few minutes later, if CloudWatch
    # shows a connection held, send its passes and back off for
    # GUARD_LINGER_SECONDS, which keeps the cluster awake a few minutes
    # more before it pauses (guard_path). A statement that never answered
    # raises, which the function's Errors alarm counts.
    # Returns the seconds it took, which the log line keeps as a measure
    # of the resume.
    def wake_database
      started = @deps.now
      @deps.database.execute("SELECT 1")
      seconds = (@deps.now - started).round(1)
      @deps.log.call({ "event" => "database_wake", "seconds" => seconds })
      seconds
    end

    # Every live app with a function, once a week, without waiting: the
    # event never reaches the database (HA-2), so the cluster stays paused.
    def warm
      apps = @store.all_apps.select { |app| app["state"] == "live" && app["stack"] == "web_app" && app["live_version"] }
      @store.record_app_activity(@deps.now) unless apps.empty?
      apps.each do |app|
        @deps.functions.invoke_async(Deployer.function_name(app["app_id"]), AppEvents::WARM, qualifier: app["live_version"])
      end
      apps.length
    end

    # A salt for this week and the next, each kept 8 days, so no visitor key
    # can be linked across weeks once its salt is gone (HA-20).
    def rotate_salt
      now = @deps.now
      [now, now + (7 * 86_400)].each do |time|
        @store.put_salt(self.class.week(time), [@deps.random.bytes(32)].pack("m0"), (time + (SALT_DAYS * 86_400)).to_i)
      end
    end

    # Ends app statements past the timeout, only while the cluster is awake
    # and an app may be using it (guard_path), in several passes a minute: the schedule's finest rate is one minute,
    # and the login can turn its statement timeout off for its own session.
    # The first pass also closes any database over the size cap, so a full
    # one is closed within a minute rather than at the next hourly figures,
    # and drops what a stopped making or drop of a database left
    # (reap_database_leftovers).
    def database_guard
      # The clock starts before CloudWatch is asked, so a slow answer
      # counts against the run's budget too.
      started = @deps.now
      return 0 unless awake?
      path = guard_path
      @deps.log.call({ "event" => "database_guard", "path" => path })
      return 0 unless %w[app_requests connections_held].include?(path)

      begin
        guard_passes(started)
      ensure
        @store.record_guard_sent(@deps.now)
      end
    end

    # The passes themselves, after guard_path allowed them.
    def guard_passes(started)
      ended = 0
      database = AppDatabase.new(@deps.database, log: @deps.log)
      GUARD_PASSES.times do |pass|
        if pass.positive?
          break if @deps.now - started + GUARD_PAUSE > GUARD_BUDGET
          @deps.sleeper.call(GUARD_PAUSE)
        end
        ended += database.end_long_statements!
        next unless pass.zero?
        close_full_databases(database)
        reap_database_leftovers(database, started)
        reassert_timeouts(database, started)
      end
      ended
    end

    # Once a run, every app login's two timeouts set again
    # (AppDatabase#reassert_timeouts!). A failure is logged and stops
    # nothing: the later passes still end long statements and idle
    # sessions, which hold whatever the settings are. It is given at most
    # TIMEOUTS_SECONDS, and never more than is left of the run's
    # GUARD_BUDGET; with too little left it is not sent.
    def reassert_timeouts(database, started)
      left = [TIMEOUTS_SECONDS, GUARD_BUDGET - (@deps.now - started)].min
      return unless AppDatabase.enough_time?(left)
      database.reassert_timeouts!(timeout: left)
    rescue StandardError => e
      @deps.log.call({ "event" => "database_timeouts_failed", "error" => e.class.name })
    end

    # The hourly fold of the router's lines into each app's figures, with
    # image sizes from the registry, and database sizes only while the
    # cluster is already awake (HA-12, HA-20).
    def figures
      now = @deps.now
      unwritten = []
      from = figures_from(now)
      day_rows = @deps.logs.query(from, now,
                                  "filter ispresent(app) | stats sum(view) as views, sum(woke) as wakeups, " \
                                  "sum(error) as errors by app, datefloor(@timestamp, 1d) as day")
      apps = @store.all_apps
      # Only for an app this release may work on (Store#workable_rows) that
      # is live or reserved: a removal deletes the figures (HA-20), and
      # the write is refused once the app is being removed (Store#put_day).
      known = apps.select { |app| %w[live reserved].include?(app["state"]) }.to_set { |app| app["app_id"] }
      # The days this run wrote, by app, which its summary counts as
      # written: an eventually consistent read may not see them yet.
      written = Hash.new { |hash, app_id| hash[app_id] = {} }
      day_rows.each do |row|
        next unless known.include?(row["app"])
        day = row["day"].to_s[0, 10]
        counts = { "views" => row["views"].to_i, "wake_ups" => row["wakeups"].to_i, "server_errors" => row["errors"].to_i }
        put = unless_busy(row["app"], unwritten) { @store.put_day(row["app"], day, counts) }
        written[row["app"]][day] = counts.merge("day" => day) if put
      end
      # An app one of whose days was not written keeps the summary it had:
      # one as of now would leave that day out.
      days_unwritten = unwritten.to_set
      # Every app's days were written from a read that began at a midnight
      # and covered each date before today whole: the next fold need read
      # no further back than today. A fold with any day unwritten leaves
      # the record as it was, so the next one reads those dates again.
      @store.record_figures_folded((now.utc.to_date - 1).iso8601) if days_unwritten.empty?
      week_rows = @deps.logs.query(now - (7 * 86_400), now,
                                   "filter ispresent(app) | stats count_distinct(visitor) as visitors, " \
                                   "max(@timestamp) as last_visit by app")
      weekly = week_rows.to_h { |row| [row["app"], row] }
      cluster = awake? ? AppDatabase.new(@deps.database, log: @deps.log) : nil
      sizes = cluster&.sizes
      limits = cluster&.limits
      sessions = cluster&.session_counts

      stores = { read_seconds: 0, bytes: 0, repositories: 0, unread: [], unstarted: [] }
      # From another app each hour, so that when the image reads run out
      # of time it is not always the same repositories that go unread.
      apps.rotate(apps.empty? ? 0 : (now.to_i / 3600) % apps.length).each do |app|
        next unless %w[live reserved].include?(app["state"])
        app_id = app["app_id"]
        since = (now.utc.to_date - 6).iso8601
        stored = @store.days(app_id).to_h { |item| [item["day"], item] }
        last7 = stored.merge(written.fetch(app_id, {})).values.select { |item| item["day"] >= since }
        row = weekly[app_id] || {}
        set = {}
        unless days_unwritten.include?(app_id)
          set["figures"] = {
            "as_of" => Time3339.format(now),
            "views_7d" => last7.sum { |item| item["views"].to_i },
            "wake_ups_7d" => last7.sum { |item| item["wake_ups"].to_i },
            "server_errors_7d" => last7.sum { |item| item["server_errors"].to_i },
            "visitors_7d" => row["visitors"].to_i,
            "last_visit_at" => row["last_visit"] ? Time3339.format(Time.parse("#{row["last_visit"]} UTC")) : app.dig("figures", "last_visit_at")
          }
        end
        images = image_store(app, set, stores)
        if sizes&.key?(app_id)
          set["database_size_bytes"] = sizes[app_id]
          database_limit(app, sizes[app_id], limits[app_id], sessions.fetch(app_id, 0))
        end
        unless_busy(app_id, unwritten) { @store.update_app_figures(app_id, set) } unless set.empty?
        prune_images(app, images, stores)
      end
      # Before the mends and the sweep, so the alarm on the sum has its
      # line whatever they meet. unread: the repositories counted as last
      # recorded.
      @deps.log.call({ "event" => "image_store_size", "bytes" => stores[:bytes], "repositories" => stores[:repositories],
                       "unread" => stores[:unread].length })
      reconcile_edge
      counted = reconcile_web_places
      sweep
      # Until the count is initialized every new web app is answered 503
      # (ControlApi#uncounted!): the invocation fails, so the provisioning
      # step's check and the figures function's Errors alarm both see it
      # (infra/hosted-apps/README.md, Web app places).
      raise "the web app places' count is not initialized or not mended" unless counted
      # A write that kept meeting another transaction fails the invocation
      # too, after every other app and the sweep, so its alarm fires; the
      # next hour writes it again.
      raise "the figures of #{unwritten.uniq.join(", ")} kept meeting another write" unless unwritten.empty?
      # So does a repository that was not read whole, and an app whose
      # images' deletion could not be handed over.
      raise "#{stores[:unread].length} image repositories were not read: #{stores[:unread].first(10).join(", ")}" unless stores[:unread].empty?
      return if stores[:unstarted].empty?
      raise "the image deletions of #{stores[:unstarted].length} apps were not started: #{stores[:unstarted].first(10).join(", ")}"
    end

    # The image stores (HA-29). The seconds one run's reads of the
    # repositories may take in all before it begins no further one,
    # inside the figures function's 600 (service.yaml), and the most
    # pages it reads of one repository, 1,000 images each: a repository
    # with more is not read whole.
    IMAGE_READ_SECONDS = 240
    REPOSITORY_PAGES = 10
    # The most digests one teardown worker is handed for an app, well
    # inside an asynchronous invoke's payload; the next hour hands it
    # what is left.
    PRUNE_BATCH = 500

    # One app's repository, read once for all of this: into set go
    # image_size_bytes, the live image's size, and repository_size_bytes,
    # the sum over every image, and the sum is added to the run's total,
    # which one image_store_size line carries for the alarm on it
    # (infra/hosted-apps/alarms.yaml, ImageStoreSize).
    #
    # A repository that is not read whole (the read failed, the run's
    # IMAGE_READ_SECONDS were spent, or it has more than REPOSITORY_PAGES
    # pages) is logged and counted in the total as last recorded, or as
    # what was read of it when that is more; its recorded size is left as
    # it was, and the run fails at its end, after every other app.
    #
    # Returns the images read, none when the app has no repository or it
    # was not read at all.
    def image_store(app, set, stores)
      app_id = app["app_id"]
      recorded = app["repository_size_bytes"].to_i
      return not_read(app_id, recorded, stores, "out_of_time") if stores[:read_seconds] >= IMAGE_READ_SECONDS
      pages = 1
      began = @deps.now
      more = -> { (pages += 1) <= REPOSITORY_PAGES && stores[:read_seconds] + (@deps.now - began) < IMAGE_READ_SECONDS }
      begin
        read = @deps.registry.repository_images(app_id, more: more)
      rescue StandardError => e
        return not_read(app_id, recorded, stores, e.class.name)
      ensure
        stores[:read_seconds] += @deps.now - began
      end
      return [] unless read
      images = read[:images]
      bytes = images.sum { |image| image[:size_bytes].to_i }
      live = images.find { |image| image[:digest] == app["live_digest"] }
      set["image_size_bytes"] = live[:size_bytes] if live && live[:size_bytes]
      if read[:complete]
        set["repository_size_bytes"] = bytes
        stores[:bytes] += bytes
        stores[:repositories] += 1
      else
        not_read(app_id, [recorded, bytes].max, stores, "too_large")
      end
      images
    end

    def not_read(app_id, bytes, stores, why)
      @deps.log.call({ "event" => "image_store_read_failed", "app_id" => app_id, "error" => why })
      stores[:unread] << app_id
      stores[:bytes] += bytes
      []
    end

    # Hands the images read that the app is not holding
    # (Images.held_digests), PRUNE_BATCH at most and from another place
    # in the list each hour, to a teardown worker,
    # which deletes those nothing may bring live by then (Images.prune);
    # the figures function's role may not delete. A hand-over that fails
    # is logged, the other apps go on, and the run fails at its end; the
    # next hour hands them again.
    def prune_images(app, images, stores)
      digests = images.map { |image| image[:digest] } - [app["live_digest"]]
      return if digests.empty?
      digests -= Images.held_digests(@deps, app)
      return if digests.empty?
      # Each hour's batch begins where the last one ended, so images the
      # registry will not delete never keep the others from their turn.
      digests = digests.rotate(((@deps.now.to_i / 3600) * PRUNE_BATCH) % digests.length).first(PRUNE_BATCH)
      @deps.functions.invoke_async(@deps.config.teardown_function_name, { "prune_images" => app["app_id"], "digests" => digests })
    rescue StandardError => e
      @deps.log.call({ "event" => "image_prune_not_started", "app_id" => app["app_id"], "error" => e.class.name })
      stores[:unstarted] << app["app_id"]
    end

    # Where the day query begins: midnight of the oldest UTC date no fold
    # read whole (Store#figures_folded_through), and never later than
    # midnight of yesterday, so a line the logs took in late is counted
    # the next day; never earlier than FIGURE_REACH_DAYS before today. A
    # window that begins at a midnight reads every date before today
    # whole, so each count it writes is complete.
    def figures_from(now)
      today = now.utc.to_date
      folded = @store.figures_folded_through
      first = [folded ? Date.iso8601(folded) + 1 : today - FIGURE_REACH_DAYS, today - 1].min
      first = [first, today - FIGURE_REACH_DAYS].max
      Time.utc(first.year, first.month, first.day)
    end

    # A figures write that meets another transaction on the app (Busy) is
    # tried again after BUSY_PAUSE seconds, doubled each time, BUSY_TRIES
    # times in all; then it is logged and left (unwritten), and the run
    # goes on with the other apps.
    BUSY_TRIES = 3
    BUSY_PAUSE = 0.2

    def unless_busy(app_id, unwritten)
      BUSY_TRIES.times do |try|
        return yield
      rescue Busy
        @deps.sleeper.call(BUSY_PAUSE * (2**try)) if try < BUSY_TRIES - 1
      end
      @deps.log.call({ "event" => "figures_write_busy", "app_id" => app_id })
      unwritten << app_id
      nil
    end

    # A succeeded deploy whose cleanup has not finished this long after it
    # succeeded, the deploy worker's timeout, is cleaned up by a teardown
    # worker, for at most CLEANUP_DAYS.
    CLEANUP_RETRY_AFTER = 900
    CLEANUP_DAYS = 7

    # The hourly sweep, after the edge's mend: ends what no call or worker
    # is left to end. A deploy with no worker left is failed
    # (Store#settle_deploy); a succeeded deploy whose cleanup did not
    # finish (Deployer#clean_up!), or a switched one whose image check is
    # due (image_check_due?), is handed to a teardown worker, which runs
    # only the deploy worker's cleanup, check and repair, never its steps
    # (Deployer#repair); and a removal of an app or of one
    # deploy whose worker stopped is started again (Remover). One item's
    # failure is logged and the rest go on; the sweep then raises, so the
    # figures function's Errors alarm counts it.
    def sweep
      now = @deps.now
      failures = each_swept(-> { @store.all_deploys }) do |deploy|
        deploy = @store.settle_deploy(deploy)
        next unless cleanup_due?(deploy, now) || image_check_due?(deploy, now)
        @deps.functions.invoke_async(@deps.config.teardown_function_name, { "clean_up" => deploy["deploy_id"] })
      end
      remover = Remover.new(@deps)
      failures += each_swept(-> { @store.removing_apps }) { |app| remover.start(app) }
      failures += each_swept(-> { @store.running_deploy_removals }) { |grant| remover.start_deploy_removal(grant) }
      raise "the sweep failed for #{failures} items" if failures.positive?
    end

    # Budget's stop (gate 1, HA-13): "Stop new apps only". An SNS message
    # from the month's budget at all of it spent records the stop, and the
    # control API then refuses new apps and new deploys until the owner
    # removes the record (infra/hosted-apps/README.md, Budget stop). Live
    # apps keep serving: nothing is withdrawn from the edge and no function
    # is throttled. A failed write raises, which the stop's error alarm
    # reports.
    def budget_stop
      @store.stop_new_apps!
      @deps.log.call({ "event" => "budget_stop" })
      true
    end

    private

    def cleanup_due?(deploy, now)
      return false unless deploy["state"] == "succeeded" && deploy["cleaned_up"] != true && deploy["finished_at"]
      age = now - Time.iso8601(deploy["finished_at"])
      age > CLEANUP_RETRY_AFTER && age < CLEANUP_DAYS * 86_400
    end

    # A switched web deploy with no receipt whose version was never read
    # as running its own image, or whose repair is pending
    # (Deployer#guard_live_image!): a teardown worker checks it and
    # repairs the route (Deployer#repair), until the route is safe. Not
    # while its own worker may still run (WORKER_SECONDS from its start).
    # One that still owns the app's live route is checked however old it
    # is (a deploy an older worker failed may still be serving); one that
    # owns nothing, for at most CLEANUP_DAYS.
    def image_check_due?(deploy, now)
      return true if deploy[Deployer::REPAIR] == "pending"
      return false unless deploy["switched"] && deploy["version"] && deploy["state"] != "succeeded"
      return false if deploy[Deployer::WRONG_IMAGE] || deploy[Deployer::IMAGE_CHECKED] || deploy["started_at"].nil?
      age = now - Time.iso8601(deploy["started_at"])
      return false unless age > CLEANUP_RETRY_AFTER
      age < CLEANUP_DAYS * 86_400 || owns_live_route?(deploy)
    end

    def owns_live_route?(deploy)
      app = @store.app(deploy["app_id"])
      !app.nil? && app["state"] == "live" && app["live_deploy_id"] == deploy["deploy_id"]
    end

    # Returns the number of failures, each logged: the items' read, or
    # each item whose block raised.
    def each_swept(items)
      items.call.count do |item|
        yield item
        false
      rescue StandardError => e
        @deps.log.call({ "event" => "sweep_failed", "pk" => item["pk"], "error" => e.class.name })
        true
      end
    rescue StandardError => e
      @deps.log.call({ "event" => "sweep_failed", "error" => e.class.name })
      1
    end

    # The web app places' count and marks, initialized when they are not
    # (or another build last recounted them) and mended hourly
    # (Store#reconcile_web_places). Returns whether the count is
    # initialized afterwards with every mark mended: a mend skipped
    # because its app kept meeting another transaction fails the
    # invocation too, and so does a pass that raised (a failed scan, an
    # initialization or a repair that did not finish), whatever the count
    # already said, so the provisioning step's check cannot pass while
    # one is left.
    def reconcile_web_places
      changes = @store.reconcile_web_places(@deps.now)
      moved = changes["initialized"] || changes.values_at("taken", "released", "recorded", "recounted").any?(&:positive?)
      @deps.log.call({ "event" => "web_places_reconciled" }.merge(changes)) if moved
      return true if changes["skipped"].zero?
      @deps.log.call({ "event" => "web_places_reconcile_failed", "error" => "skipped", "skipped" => changes["skipped"] })
      false
    rescue StandardError => e
      @deps.log.call({ "event" => "web_places_reconcile_failed", "error" => e.class.name })
      false
    end

    # The edge's copy of the name table, mended hourly (EdgeSites).
    def reconcile_edge
      changes = @store.reconcile_edge
      @deps.log.call({ "event" => "edge_reconciled" }.merge(changes)) if changes
    rescue StandardError => e
      @deps.log.call({ "event" => "edge_reconcile_failed", "error" => e.class.name })
    end

    # Over 1 GB a login may not connect and its sessions end; making the
    # database read-only and revoking its writes are best effort, since the
    # login owns it and can undo both. Under it again, it may connect
    # (HA-12). The decision, the statements and the app's database_full
    # are all under the app's database lease (limit_under_lease), so no
    # deploy opens a database the cap closed meanwhile, nor records it
    # open. limit: the login's connection limit as the cluster holds it.
    def database_limit(app, bytes, limit, sessions)
      return if limit.nil? || settled?(app, bytes > AppDatabase::SIZE_LIMIT, limit, sessions)
      limit_under_lease(app["app_id"], AppDatabase.new(@deps.database, log: @deps.log), close_only: false)
    end

    # Whether the cap needs nothing done: the record says the database
    # was closed, or opened, in full (database_full is written only after
    # the statements), and the cluster still holds it so: the login's
    # connection limit is 0 exactly while it is closed, and a closed
    # database's login holds no session. A close or an open whose record
    # was never written, or that stopped half way (the limit set and the
    # sessions not ended, whatever the record already said), is therefore
    # carried out again.
    def settled?(app, full, limit, sessions)
      (app["database_full"] == true) == full && limit.zero? == full && !(full && sessions.positive?)
    end

    # The guard's part of the cap: only closing. Opening again waits for the
    # hourly figures, which read every app.
    def close_full_databases(database)
      over = database.sizes.select { |app_id, bytes| bytes > AppDatabase::SIZE_LIMIT && Ids::APP_ID.match?(app_id) }
      return if over.empty?
      limits = database.limits
      sessions = database.session_counts
      over.each_key do |app_id|
        app = @store.app(app_id)
        next unless app && limits[app_id] && !%w[removing removed].include?(app["state"])
        next if settled?(app, true, limits[app_id], sessions.fetch(app_id, 0))
        limit_under_lease(app_id, database, close_only: true)
      rescue UnsupportedFormat
        next
      end
    end

    # Under the app's database lease, taken without waiting: the size, the
    # login's connection limit and its sessions read again, compared with
    # database_full as the lease read it (settled?), and the database
    # closed (or, unless close_only, opened) with every statement fenced,
    # then the flag recorded while the lease is still this holder's. A
    # lease another holds (a deploy's database step, a removal) leaves it
    # for the next minute or hour: that holder closes or opens by the size
    # too, and the next pass sees the size again.
    def limit_under_lease(app_id, database, close_only:)
      DatabaseLease.hold(@deps, app_id, "size #{app_id}", patience: 0) do |lease|
        app = lease.app
        next if %w[removing removed].include?(app["state"])
        bytes = database.size(app_id)
        limit = database.limit(app_id)
        next if bytes.nil? || limit.nil?
        full = bytes > AppDatabase::SIZE_LIMIT
        next if settled?(app, full, limit, full ? database.sessions(app_id) : 0) || (close_only && !full)
        full ? database.close!(app_id, lease: lease) : database.open!(app_id, lease: lease)
        lease.record_full(full) unless app["database_full"] == full
      end
    rescue DatabaseLease::Held
      @deps.log.call({ "event" => "database_limit_deferred", "app_id" => app_id })
    rescue StandardError => e
      @deps.log.call({ "event" => "database_close_failed", "app_id" => app_id, "error" => e.class.name })
    end

    # At most this many apps' leftovers go in one invocation of the guard.
    REAP_APPS = 5
    # And at most this many are tried, so a pass of failures stays short.
    REAP_TRIES = 15
    # No clean-up begins later than this many seconds into the guard's
    # run: one that then takes as long as a statement may (30 seconds)
    # still ends inside the function's 55.
    REAP_BUDGET = 10
    # And every drop, and the lease's release after it, has answered or
    # been given up this many seconds into the run: each drop, the take
    # and each renewal are given only what is left until then less the
    # release's own seconds (DatabaseLease::RELEASE_SECONDS).
    REAP_END = REAP_BUDGET + 30

    # What a stopped making or drop of a database left on the cluster (a
    # sealed database a dead worker's CREATE DATABASE made, or one renamed
    # for a drop that never ran) goes, under each app's lease taken
    # without waiting, whether or not a deploy or removal of that app ever
    # comes. A holder at work keeps the lease, and its own unpublished
    # database with it; one that lost the lease is fenced out once this
    # one holds it, so what it made can no longer be published.
    def reap_database_leftovers(database, started = @deps.now)
      # The look for leftovers is given only what is left until no
      # clean-up may begin, and none begins with too little left.
      look = REAP_BUDGET - (@deps.now - started)
      return unless AppDatabase.enough_time?(look)

      apps = database.leftover_apps(timeout: look)
      return if apps.empty?
      reaped = 0
      in_time = -> { @deps.now - started <= REAP_BUDGET }
      # What a drop, the take or a renewal may still be given: nothing
      # once no clean-up may begin, and never the release's own last
      # seconds before REAP_END, which the release keeps.
      work_end = REAP_END - DatabaseLease::RELEASE_SECONDS
      time_left = -> { in_time.call ? work_end - (@deps.now - started) : 0 }
      release_left = -> { REAP_END - (@deps.now - started) }
      # Each minute begins one app further on, and only a clean-up that
      # was carried out counts toward the pass's few: apps whose drop
      # keeps failing, whose lease is held, or that this release may not
      # work on never keep the others waiting.
      apps.rotate((@deps.now.to_i / 60) % apps.length).first(REAP_TRIES).each do |app_id|
        break if reaped == REAP_APPS || !in_time.call
        next unless workable?(app_id)
        # The time is asked again before each drop, after the lease is
        # renewed: an app may have left several databases, each drop may
        # take as long as the first, and a renewal takes time too.
        done = DatabaseLease.hold(@deps, app_id, "reap #{app_id}", patience: 0, time_left: time_left,
                                                                    release_left: release_left) do |lease|
          database.drop_leftovers!(app_id, lease: lease, time_left: time_left)
        end
        break unless done
        reaped += 1
        @deps.log.call({ "event" => "database_leftovers_dropped", "app_id" => app_id })
      rescue DatabaseLease::Held
        @deps.log.call({ "event" => "database_limit_deferred", "app_id" => app_id })
      rescue StandardError => e
        @deps.log.call({ "event" => "database_close_failed", "app_id" => app_id, "error" => e.class.name })
      end
    rescue StandardError => e
      @deps.log.call({ "event" => "database_close_failed", "error" => e.class.name })
    end

    def workable?(app_id)
      !@store.app(app_id).nil?
    rescue UnsupportedFormat
      false
    end

    def awake?
      @deps.metrics.database_state == :awake
    end

    # Why the guard may touch the awake cluster this minute, or why not
    # (GUARD_ACTIVE_SECONDS): "app_requests", "draining", "backing_off",
    # "connections_held" or "quiet".
    def guard_path
      return "app_requests" if app_code_within?(GUARD_ACTIVE_SECONDS)
      return "draining" if app_code_within?(GUARD_DRAIN_SECONDS)

      now = @deps.now
      sent = @store.guard_sent_at
      since = [now - GUARD_HELD_SECONDS, sent && (sent + GUARD_LINGER_SECONDS)].compact.max
      # CloudWatch rounds a start time down to its minute, which would count
      # a minute that began inside the linger: start at the next whole one.
      since = Time.at(-(-since.to_i / 60) * 60).utc
      return "backing_off" if now - since < 60

      @deps.metrics.connections_held_since?(since) ? "connections_held" : "quiet"
    end

    def app_code_within?(seconds)
      activity = @store.app_activity_at
      (activity && @deps.now - activity <= seconds) || @deps.metrics.router_requests_within?(seconds)
    end
  end
end

require "date"
