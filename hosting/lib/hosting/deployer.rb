module Hosting
  # The deploy worker: runs one deploy as steps safe to repeat (HA-8, HA-12,
  # HA-25; ADR 0030, Pushing and images). Before every step it checks the
  # fences: the account is still active, the app is not being taken down,
  # and the deploy's grant is still the app's newest.
  class Deployer
    HEALTH_CHECK_SECONDS = 120
    HEALTH_CHECK_PAUSE = 5
    MEMORY = 512
    TIMEOUT = 60
    RESERVED_CONCURRENCY = 2
    # What Lambda keeps unreserved of the account's quota (Config.web_app_places).
    LAMBDA_UNRESERVED = 100
    # The database URL's TLS setting. The cluster refuses a connection
    # without TLS. Web apps are npm apps, and node-postgres reads
    # sslmode=require as a full certificate check against Node's own store,
    # which lacks the RDS authority, so every connection failed (the spike,
    # pg 8.13.1). no-verify is node-postgres's spelling of libpq's require:
    # TLS without the certificate check.
    DATABASE_SSLMODE = "sslmode=no-verify".freeze

    STEP_FAILURES = {
      "database" => "database_failed", "function" => "function_failed", "migrate" => "migration_failed",
      "health_check" => "health_check_failed"
    }.freeze

    # The site unpacker's timeout (SiteUnpack in service.yaml, which
    # infra/hosted-apps/test_templates.py compares with this); the wait is
    # a little longer, so its own answer arrives first.
    UNPACKER_TIMEOUT = 600
    UNPACK_WAIT = UNPACKER_TIMEOUT + 10
    # Added to the time by which an unpacker whose answer never came has
    # ended: the request may have been accepted after the wait gave up.
    UNPACK_MARGIN = 30
    RECEIPT_TRIES = 3
    UNPACK_FAILURES = %w[image_invalid image_not_found].freeze
    # The largest image a deploy runs, by its compressed size in the
    # registry (HA-29): 1 GiB, about thirteen times the measured to-do app's
    # image and inside Lambda's 10 GB limit on an image's unpacked size.
    MAX_IMAGE_BYTES = 1024**3

    FINISHED = %w[succeeded failed].freeze

    # No step up to and including the switch begins this long after the
    # deploy started: a worker delivered late, or a retry after a timeout,
    # fails the deploy instead, so a deploy the helper stopped following
    # (HostedTimings.followAtMost, this and 2 minutes) never goes live
    # afterwards. A deploy already switched is live and goes on to its
    # receipt.
    DEADLINE = 900

    # Each router keeps an app's name entry for Router::CACHE_SECONDS and
    # then may wait Router::OTHER_WAIT on the version it read. The version
    # and files the switch replaced are deleted only after both and a
    # margin, so no router invokes a version that is gone (a 502) or reads
    # files that are gone (a 404). The deploy has succeeded by then. (A
    # method: the router's file loads after this one.)
    def self.cleanup_pause
      Router::CACHE_SECONDS + Router::OTHER_WAIT + 5
    end

    # The pause before a throttled invoke is sent again: 100 to 300 ms,
    # jittered so requests that were throttled together do not return
    # together. A throttled invoke never ran (InvokeThrottled), so sending
    # it again is safe for any method.
    def self.throttle_pause(random)
      0.1 + random.rand * 0.2
    end

    def initialize(deps)
      @deps = deps
      @store = deps.store
      @config = deps.config
    end

    def self.function_name(app_id)
      "app-#{app_id}"
    end

    # Where a static deploy's site unpacker writes its files.
    def self.site_prefix(deploy)
      "sites/#{deploy["app_id"]}/#{deploy["deploy_id"]}/"
    end

    # A removal or account teardown (HA-24) can begin while this deploy
    # waits inside a step, after the step's fence passed: the removal's own
    # pass may then run before the step makes the function, the site files
    # or the database, or fail on them while they are being made (a login
    # that owns a database cannot be dropped). So every run, a retry of a
    # finished deploy included, ends by finishing the removal itself if one
    # has begun (finish_removal!). The removal marks the app before its
    # deletes, and this check follows the deploy's last write, so either
    # the removal's deletes see what the deploy made or this check sees the
    # removal. If finishing fails, the run raises, and Lambda's two retries
    # of the deploy worker (DeployRetries in service.yaml) run it again.
    #
    # Who may withdraw or delete what, by the state the app is in when the
    # worker looks. "Bound" is bound?: the deploy matches its grant and
    # its app; it is checked on every run, a retry of a finished deploy
    # included, and "the account" is always the bound app's own, never a
    # field of the deploy record alone.
    #
    #   App and account           | Deploy worker, in a step      | Deploy worker, end of a run   | Removal (Remover#run)
    #   --------------------------+-------------------------------+-------------------------------+----------------------
    #   not bound, any state      | nothing: fails before a step  | nothing                       | (its own business)
    #   reserved or live, account | makes its own; after its      | nothing                       | (none has begun)
    #     active or disabled      | switch, deletes the version,  |                               |
    #                             | files and image it replaced   |                               |
    #   removing, or account      | nothing more, and no delete   | Remover#run: the route, then  | the route, then all
    #     tearing down and the    | or drop: stopped by fence!,   | all the app holds, then       | the app holds, then
    #     app not yet removed     | the database lease's checks   | "removed"; if the removal     | "removed"
    #                             | and the conditional writes    | ended meanwhile, as below     |
    #   removed                   | nothing more, as above        | Remover#clear: what the app   | nothing: it has ended
    #                             |                               | still holds; its route went   |
    #                             |                               | before it was marked removed  |
    #
    # The conditional writes, each refused once the other side got there:
    #
    #   Write                              | Written only while
    #   -----------------------------------+------------------------------------------------------
    #   the route to the new version       | the name is this app's and not removed
    #   the app's live fields (switch)     | the app is not removing or removed
    #   a site unpack's record, before the | the app is not removing or removed (one transaction;
    #     unpacker is asked                |   a removal reads the records after its mark)
    #   "succeeded" and the receipt        | the deploy has not failed, the app is live on this
    #                                      |   deploy, and its account is not disabled, tearing
    #                                      |   down or torn down (one transaction)
    #   "failed"                           | the deploy has not succeeded or failed: a stored
    #                                      |   receipt is never left on a failed deploy
    #   "removing" (Remover)               | the app is not removed
    #   "removed" and the place given back | the app is removing; only the writer gives it back
    #
    # A site's files are the one thing another function writes: the site
    # unpacker, which may outlive the wait for it. Its record says until
    # when, and a removal ends only after that (Remover#clear_site).
    def run(deploy_id)
      @deploy = @store.deploy(deploy_id) or return nil
      @grant = @store.grant(@deploy["grant_id"])
      bound = bound?
      # Before any fence: a switched version that still serves is checked,
      # and repaired, whether or not its grant may still sign a receipt.
      guard_live_image! if bound
      if FINISHED.include?(@deploy["state"])
        # a retry of a finished deploy
      elsif bound
        run_steps(deploy_id)
      else
        fail_deploy("internal", "the deploy does not match its grant")
      end
      if bound
        clean_up!
        finish_removal!
      end
      @deploy
    end

    # The teardown worker's part of a deploy the hourly sweep hands over
    # (Jobs#sweep): a switched version that still serves is checked and its
    # route repaired (guard_live_image!), a repair left pending is tried
    # again, and a succeeded deploy's cleanup is finished. Nothing else:
    # it never claims the deploy, runs a step, signs a receipt or fails a
    # deploy but for its image. The teardown function has no receipt keys,
    # and the deploy's own worker may still be running; a receipt not yet
    # signed is left to that worker's redelivery, and a deploy no worker
    # is left to end is failed by the sweep (Store#settle_deploy).
    def repair(deploy_id)
      @deploy = @store.deploy(deploy_id) or return nil
      @grant = @store.grant(@deploy["grant_id"])
      return @deploy unless bound?
      guard_live_image!
      clean_up!
      finish_removal!
      @deploy
    end

    # A deploy whose version this deploy replaced, found running another
    # image when it was to go back (Deployer.restorable_previous), has its
    # repair run now, once neither the app nor the route names its version
    # any more, so its version is deleted and a router that still holds a
    # route to it reads the route again at once (Router#call). A failure
    # is logged; the deploy's repair stays pending for the hourly sweep.
    def self.retire_wrong_previous(deps, deploy)
      previous_id = previous_id(deps.store, deploy)
      previous = previous_id && deps.store.deploy(previous_id)
      return unless previous && previous[WRONG_IMAGE] && previous[REPAIR] == "pending"
      new(deps).repair(previous_id)
    rescue StandardError => e
      deps.log.call({ "event" => "deploy_repair_failed", "deploy_id" => previous_id, "error" => e.class.name })
    end

    private

    # The worker that runs a deploy's steps, and until when it holds it:
    # WORKER_SECONDS from its claim, the deploy function's timeout
    # (service.yaml), after which that worker has certainly stopped. Only
    # one delivery of the worker runs the steps; another one, while the
    # first holds the deploy (a repeated start, or Lambda delivering
    # twice), stops before any side effect (DuplicateWorker).
    WORKER = "worker".freeze
    WORKER_UNTIL = "worker_until".freeze
    WORKER_SECONDS = 900

    def run_steps(deploy_id)
      @worker = SecureRandom.uuid
      begin
        @store.update_deploy(deploy_id, set: { WORKER => @worker, WORKER_UNTIL => Time3339.format(@deps.now + WORKER_SECONDS) },
                                        condition: { not_in: { "state" => FINISHED },
                                                     below: { WORKER_UNTIL => Time3339.format(@deps.now) } })
      rescue ConditionFailed
        @deploy = @store.deploy(deploy_id)
        return @deploy if FINISHED.include?(@deploy["state"])
        raise DuplicateWorker
      end
      begin
        perform_steps(deploy_id)
      ensure
        release_worker(deploy_id)
      end
    rescue DuplicateWorker
      @deps.log.call({ "event" => "deploy_duplicate_worker", "deploy_id" => deploy_id, "step" => @step })
      @deploy = @store.deploy(deploy_id)
    end

    def release_worker(deploy_id)
      @store.update_deploy(deploy_id, remove: [WORKER, WORKER_UNTIL], condition: { equals: { WORKER => @worker } })
    rescue ConditionFailed
      nil
    end

    # A deploy already switched (a retry after a timeout while signing)
    # goes straight to its receipt: its migration and health check ran
    # before the switch, and the version they ran on is serving. Each
    # step's write is made only while this worker holds the deploy.
    def perform_steps(deploy_id)
      @step = nil
      @manifest = @grant["manifest"]
      (@deploy["switched"] ? %w[receipt] : steps).each do |step|
        fence!
        past_deadline! unless @deploy["switched"]
        @step = step
        begin
          @deploy = @store.update_deploy(deploy_id, set: { "state" => "running", "step" => step,
                                                            "step_started_at" => Time3339.format(@deps.now) },
                                                    condition: { not_in: { "state" => FINISHED }, equals: { WORKER => @worker } })
        rescue ConditionFailed
          # Failed since this run read it (Store#settle_deploy), or another
          # worker took it over.
          @deploy = @store.deploy(deploy_id)
          return @deploy if FINISHED.include?(@deploy["state"])
          raise DuplicateWorker
        end
        send("step_#{step}")
      end
      @deploy
    rescue DuplicateWorker
      raise
    rescue DeployFailure => e
      settle_failure(deploy_id, e.code, e.message)
    rescue StandardError => e
      @deps.log.call({ "event" => "deploy_error", "deploy_id" => deploy_id, "step" => @step, "error" => e.class.name })
      settle_failure(deploy_id, STEP_FAILURES.fetch(@step, "internal"), "the #{@step || "deploy"} step failed")
    end

    # A deploy this worker last read unswitched fails only while it is
    # still unswitched: a switch whose answer was lost may have committed
    # after its read back (Store#switch!). When it did, the deploy is live
    # and goes on to its receipt.
    def settle_failure(deploy_id, code, message)
      unswitched = !@deploy["switched"]
      fail_deploy(code, message, unswitched: unswitched)
      return @deploy unless unswitched && @deploy["switched"] && !FINISHED.include?(@deploy["state"])
      @deps.log.call({ "event" => "deploy_switch_found", "deploy_id" => deploy_id })
      perform_steps(deploy_id)
    end

    # The rest of a removal or teardown of this deploy's app that began
    # during the deploy, by the table above; only a bound deploy gets here.
    # An app whose removal has not ended is removed by the removal's own
    # steps, the route first, so nothing answers while the rest is deleted
    # or if a delete fails. An app already removed has no route, and only
    # what it still holds is cleared; that is also what happens when the
    # removal's own run ends between this look and Remover#run's (its
    # deletes may all have come before this deploy made the function), so
    # Remover#run is asked to sweep. Other apps of an account being torn
    # down are the teardown worker's; this run only marks the account torn
    # down once none is left. The deploy worker runs with the deploy
    # role, which holds the rights of a removal too (the teardown worker has
    # a role of its own), and every step is safe to repeat, also alongside
    # the teardown worker's own run.
    def finish_removal!
      app = @store.app(app_id)
      tearing_down = %w[tearing_down torn_down].include?(@store.account(app["account_id"])["state"])
      return unless %w[removing removed].include?(app["state"]) || tearing_down
      Remover.new(@deps).run(app_id, sweep: true)
      Teardown.new(@deps).settle(app["account_id"]) if tearing_down
    rescue StandardError => e
      @deps.log.call({ "event" => "deploy_removal_unfinished", "deploy_id" => @deploy["deploy_id"], "error" => e.class.name })
      raise
    end

    def steps
      if @manifest["stack"] == "static_site"
        %w[image function switch receipt]
      elsif @manifest["database"]
        %w[image database function migrate health_check switch receipt]
      else
        %w[image function health_check switch receipt]
      end
    end

    def app_id
      @deploy["app_id"]
    end

    def function_name
      self.class.function_name(app_id)
    end

    def digest
      @deploy["image_digest"]
    end

    # The control API's role may write the records (ADR 0030, Hosting
    # service), so the worker checks, before any step, that the deploy is
    # the one its grant made: the grant names this deploy, the same app,
    # account and digest, and the app's own action, task and workspace, and
    # the deploy started before the grant expired. It cannot tell a grant
    # the role wrote whole from one the control API issued. The same check
    # decides whether the end of a run may finish a removal of that app.
    def bound?
      app = @grant && @store.app(@deploy["app_id"])
      ok = app &&
           @grant["deploy_id"] == @deploy["deploy_id"] &&
           @grant.values_at("app_id", "account_id", "image_digest") == @deploy.values_at("app_id", "account_id", "image_digest") &&
           @grant.values_at("account_id", "action_id", "task_id", "workspace_id") ==
           app.values_at("account_id", "action_id", "task_id", "workspace_id") &&
           @grant.dig("manifest", "stack") == app["stack"] &&
           Time.iso8601(@deploy["started_at"]) <= Time.iso8601(@grant["expires_at"])
      @deps.log.call({ "event" => "deploy_binding_mismatch", "deploy_id" => @deploy["deploy_id"] }) unless ok
      ok ? true : false
    rescue ArgumentError, TypeError
      @deps.log.call({ "event" => "deploy_binding_mismatch", "deploy_id" => @deploy["deploy_id"] })
      false
    end

    def past_deadline!
      return unless @deps.now - Time.iso8601(@deploy["started_at"]) > DEADLINE
      raise DeployFailure.new("internal", "the deploy did not reach its switch within #{DEADLINE / 60} minutes")
    end

    # HA-23, HA-24, a newer grant and a Waive: each stops the deploy at its
    # next step.
    def fence!
      account = @store.account(@deploy["account_id"])
      raise DeployFailure, "account_locked" if account["state"] == "disabled"
      raise DeployFailure, "account_deleted" if %w[tearing_down torn_down].include?(account["state"])
      @app = @store.app(app_id)
      raise DeployFailure, "app_removed" if %w[removing removed].include?(@app["state"])
      raise DeployFailure, "superseded" unless @app["latest_grant_id"] == @deploy["grant_id"]
      raise DeployFailure.new("superseded", "the deploy was waived") if @store.grant(@deploy["grant_id"])&.fetch("revoked", nil)
    end

    # --- Steps -------------------------------------------------------------

    # Only the approved digest runs (HA-7): the grant's, checked in the app's
    # own repository.
    # The image is there and its compressed size, as the registry reports
    # it, is at most MAX_IMAGE_BYTES (HA-29). A size the registry does not
    # report fails too.
    def step_image
      image = @deps.registry.image(app_id, digest)
      raise DeployFailure, "image_not_found" unless image
      size = image[:size_bytes]
      raise DeployFailure.new("image_invalid", "the image's size is not known") unless size.is_a?(Integer)
      return if size <= MAX_IMAGE_BYTES
      raise DeployFailure.new("image_invalid", "the image is #{size} bytes, over #{MAX_IMAGE_BYTES} bytes")
    end

    # Under the app's database lease (DatabaseLease; ADR 0035), held from
    # before the first look until after the last statement: the fences
    # (fence!) are asked again before every statement, so a newer grant, a
    # Waive of this one, a lock, a removal or a teardown stops the step at
    # its next statement, and a worker that lost the lease while it paused
    # runs nothing more. The password is chosen only under the lease: the
    # one every version that may serve holds (current_password), or new
    # when none uses the database. Whichever of the login and the database
    # is not there, this deploy's grant is recorded as its maker before the
    # first statement that makes it; a deploy that finds one there records
    # nothing for it, whoever made it. Whether the database is closed at
    # the size cap follows its size as the cluster holds it now, and is
    # recorded after the statements. Nothing here drops the app's
    # database: a removal that began meanwhile drops what is there under
    # its own lease (finish_removal!).
    def step_database
      database = AppDatabase.new(@deps.database, log: @deps.log)
      sends_until = Time.iso8601(@deploy.fetch(WORKER_UNTIL))
      DatabaseLease.hold(@deps, app_id, "deploy #{@deploy["deploy_id"]}", valid: -> { fence! }, sends_until: sends_until) do |lease|
        lease.clear_dropping if lease.app[Store::WAIVE_DROPPING]
        @password = current_password(lease.app) || [@deps.random.bytes(32)].pack("m0").tr("+/", "-_").delete("=")
        full = database.ensure!(app_id, @password, lease: lease, making: ->(resource) { lease.record_maker(resource, @deploy["grant_id"]) })
        lease.record_full(full) unless lease.app["database_full"] == full
      end
    rescue DeployFailure
      raise
    rescue DatabaseLease::Held
      raise DeployFailure.new("database_failed", "another operation holds the app's database; deploy again")
    rescue DatabaseLease::Lost, AppDatabase::Fenced
      fence!
      raise DeployFailure.new("database_failed", "another operation took over the app's database; deploy again")
    rescue StandardError
      # A statement that failed while a removal, lock or newer grant took
      # over fails the deploy for that.
      fence!
      raise
    end

    # Makes the app's function (the block), recording who makes it
    # (Store#begin_resource) before the first operation and the grant as
    # its owner once it was made (Store#confirm_resource), unless the app
    # has a confirmed owner of it already (Store.owner): a deploy that only
    # reuses it records nothing. A claim another deploy left behind (an
    # attempt, or a grant an earlier release recorded before it made
    # anything, Store.claim) is reconciled first, only while this deploy's
    # grant is still the app's newest and the claim's own worker has ended:
    # when the function is there (exists), this deploy's grant adopts it;
    # otherwise the claim goes. A deploy that cannot record its own attempt
    # or an owner, or whose confirmation is refused, fails. The function
    # holds no data: whose it is decides only whether a Waive takes the
    # whole app (Remover#remove_deploy), never a drop.
    def own_resource!(resource, exists)
      return yield if @app && Store.owner(@app, resource)
      grant_id = @deploy["grant_id"]
      token = "#{grant_id}/#{@deps.random.bytes(8).unpack1("H*")}"
      mine = false
      owned = false
      RESOURCE_TRIES.times do
        app = @store.app(app_id)
        break if app.nil?
        if Store.owner(app, resource)
          owned = true
          break
        end
        claim, legacy = Store.claim(app, resource)
        begin
          if claim.nil?
            @store.begin_resource(app_id, resource, token, grant_id)
            mine = true
          elsif exists.call
            @store.adopt_resource(app_id, resource, claim, grant_id, legacy: legacy)
            owned = true
          else
            @store.clear_claim(app_id, resource, claim, grant_id, legacy: legacy)
            next
          end
          break
        rescue ConditionFailed
          next
        end
      end
      unowned!(resource, "another deploy is making the app's #{resource}") unless mine || owned
      result = yield
      confirm!(resource, token) if mine
      result
    end

    RESOURCE_TRIES = 4

    def unowned!(resource, message)
      raise DeployFailure.new(STEP_FAILURES.fetch(resource.to_s), "#{message}; deploy again")
    end

    # A refusal means another deploy reconciled the attempt meanwhile:
    # what this one made is not its own, and it goes no further.
    def confirm!(resource, token)
      @store.confirm_resource(app_id, resource, token)
    rescue ConditionFailed
      unowned!(resource, "another deploy took over the making of the app's #{resource}")
    end

    def step_function
      @manifest["stack"] == "static_site" ? unpack_site : publish_version
    end

    # The migrate and health check events run app code outside the router:
    # the database guard counts each as an app request (Jobs#guard_path),
    # from before the event until it answered.
    def step_migrate
      @store.record_app_activity(@deps.now)
      result = begin
        invoke(AppEvents::MIGRATE)
      ensure
        @store.record_app_activity(@deps.now)
      end
      raise DeployFailure, "migration_failed" unless result && result[:function_error].nil? && AppEvents.migrated?(result[:payload])
    end

    # At most HEALTH_CHECK_SECONDS in all: each probe waits only for what is
    # left of them (whole seconds, the invoke client's read timeout), and an
    # answer that still arrives after the deadline does not count.
    def step_health_check
      # Before the deadline is set, so a slow write takes none of it; the
      # whole check is within the guard's GUARD_ACTIVE_SECONDS of it.
      @store.record_app_activity(@deps.now)
      deadline = @deps.now + HEALTH_CHECK_SECONDS
      loop do
        left = [TIMEOUT, (deadline - @deps.now).floor].min
        raise DeployFailure, "health_check_failed" if left < 1
        result = invoke(AppEvents.http(method: "GET", path: @manifest["health_check_path"], host: host,
                                       headers: { "user-agent" => "leverage-hosting-health-check" }, now: @deps.now), timeout: left)
        return if result && result[:function_error].nil? && answered_ok?(result[:payload]) && @deps.now <= deadline
        raise DeployFailure, "health_check_failed" if @deps.now + HEALTH_CHECK_PAUSE > deadline
        @deps.sleeper.call(HEALTH_CHECK_PAUSE)
      end
    end

    # The route moves to the new version only now, after its health check
    # passed; a failure before this leaves the live version answering. The
    # route, the app's live fields and the deploy's switched mark are one
    # transaction (Store#switch!), refused once the app is being removed,
    # a newer grant came, or a Waive revoked this one. What it replaces is
    # recorded in the same transaction, from the app as last read, and only
    # while the app is still live on that deploy: a Waive's restore
    # meanwhile is read again and recorded instead. The deadline holds at
    # the transaction itself, not only before the step: a worker that
    # entered the switch just before it does not commit after it
    # (Store#switch!, PastDeadline), however long its reads took.
    def step_switch
      static = @manifest["stack"] == "static_site"
      target = static ? @deploy["site_prefix"] : @deploy["version"]
      deadline = Time.iso8601(@deploy["started_at"]) + DEADLINE
      SWITCH_TRIES.times do
        begin
          @deploy = @store.switch!(@deploy, @app["name"], deadline: deadline,
                                   route: { "state" => "live", "kind" => static ? "static" : "function", "target" => target },
                                   app_set: {
                                     "state" => "live", "live_version" => static ? nil : target,
                                     "live_site_prefix" => static ? target : nil, "live_digest" => digest,
                                     "live_deploy_id" => @deploy["deploy_id"], "deployed_at" => Time3339.format(@deps.now),
                                     "manifest" => @manifest
                                   }.merge(Store.live_record(@app, @deploy["grant_id"])), replaced: replaced(@app), live_deploy_id: @app["live_deploy_id"])
          return
        rescue ConditionFailed
          read = @app["live_deploy_id"]
          fence! # reads the app again
          # A Waive of an earlier grant is dropping the database or login
          # that grant made, on an app that has never been live
          # (Store::WAIVE_DROPPING): its mark was written first, so this
          # switch is the one that gives way.
          if @app[Store::WAIVE_DROPPING]
            raise DeployFailure.new("internal", "a Waive was removing what an earlier deploy made; deploy again")
          end
          raise DeployFailure, "app_removed" if @app["live_deploy_id"] == read
        end
      end
      raise DeployFailure, "superseded"
    rescue PastDeadline
      raise DeployFailure.new("internal", "the deploy did not reach its switch within #{DEADLINE / 60} minutes")
    end

    SWITCH_TRIES = 3

    # What the switch replaces, as a Waive puts it back
    # (Remover#restore_previous!) and a later cleanup deletes it.
    def replaced(app)
      {
        "previous_version" => app["live_version"], "previous_digest" => app["live_digest"],
        "previous_site_prefix" => app["live_site_prefix"], "previous_deploy_id" => app["live_deploy_id"],
        "previous_deployed_at" => app["deployed_at"], "previous_manifest" => app["manifest"]
      }
    end

    # After the receipt, so a failure here never fails a deploy that is
    # live and signed (HA-11): it is logged, and the deploy stays
    # succeeded. What goes is what the deploy before this one replaced, two
    # versions back: the version this deploy replaced stays, so a Waive of
    # this deploy after the local API refused its receipt (FR-178) can put
    # it back (Remover#restore_previous!). The deploy before is marked
    # first (previous_retired), so a Waive of it never puts back what is
    # being deleted. Nothing the app now serves is deleted, whatever a later
    # deploy did meanwhile; the previous version goes before its image
    # (deleting an image a version uses would make that version Inactive);
    # the image only if nothing may still bring it live (Images), and a
    # static site's files only once the edge no longer names them
    # (EdgeSites.delete_retired). Files the edge still names are kept, the
    # deploy is not marked cleaned up, and the hourly sweep hands it to a
    # teardown worker later (Jobs#sweep).
    def clean_up!
      return unless @deploy["state"] == "succeeded" && !@deploy["cleaned_up"]
      before = @deploy["previous_deploy_id"] && @store.deploy(@deploy["previous_deploy_id"])
      retired = before && before.values_at("previous_version", "previous_site_prefix", "previous_digest")
      unless retired&.any?
        @deploy = @store.update_deploy(@deploy["deploy_id"], set: { "cleaned_up" => true })
        return
      end
      @store.update_deploy(before["deploy_id"], set: { "previous_retired" => true })
      @deps.sleeper.call(self.class.cleanup_pause)
      app = @store.app(app_id)
      old_version, old_prefix, old_digest = retired
      if old_version && ![@deploy["version"], before["version"], app["live_version"]].include?(old_version)
        @deps.functions.delete_version(function_name, old_version)
      end
      files_gone = true
      if old_prefix && ![@deploy["site_prefix"], before["site_prefix"], app["live_site_prefix"]].include?(old_prefix)
        files_gone = EdgeSites.delete_retired(@deps, app["name"], old_prefix)
      end
      if old_digest && ![digest, before["image_digest"]].include?(old_digest) &&
         Images.delete_unused(@deps, app_id, old_digest) == :busy
        files_gone = false
      end
      if files_gone
        @deploy = @store.update_deploy(@deploy["deploy_id"], set: { "cleaned_up" => true })
      else
        @deps.log.call({ "event" => "deploy_cleanup_pending", "deploy_id" => @deploy["deploy_id"] })
      end
    rescue StandardError => e
      @deps.log.call({ "event" => "deploy_cleanup_failed", "deploy_id" => @deploy["deploy_id"], "error" => e.class.name })
    end

    # A web app's version is read again before signing: a deploy tried
    # again after its switch comes straight here, and its version may have
    # been published before publications were bound to their own update
    # (publish_version), so the receipt never names a digest the version
    # does not run.
    def step_receipt
      check_version_image! unless @manifest["stack"] == "static_site"
      fields = {
        "grant_id" => @grant["grant_id"], "address" => @config.address(@app["name"]),
        "image_digest" => digest, "action_id" => @grant["action_id"], "task_id" => @grant["task_id"],
        "workspace_id" => @grant["workspace_id"], "signed_at" => Time3339.format(@deps.now)
      }
      publish_receipt(Receipt.sign(fields, key: @config.current_key, signer: @deps.signer))
    end

    # The receipt says the digest is at the address, so it is stored, with
    # "succeeded", only while that still holds: the app is live on this
    # deploy and its account may deploy (Store#succeed_deploy). A take-down,
    # teardown, lock or newer deploy that came first, even while the
    # receipt was being signed, fails the deploy instead, with the failure
    # the fence gives for it. An answer that leaves it unknown whether the
    # transaction was committed (a lost connection) is settled by
    # fail_deploy, which never writes over "succeeded".
    def publish_receipt(receipt)
      tries = 0
      begin
        @deploy = @store.succeed_deploy(@deploy, set: {
                                          "state" => "succeeded", "receipt" => receipt, "signed_at" => receipt["signed_at"],
                                          "finished_at" => Time3339.format(@deps.now)
                                        })
      rescue Busy
        retry if (tries += 1) < RECEIPT_TRIES
        raise
      end
    rescue ConditionFailed
      fence!
      raise DeployFailure, "superseded"
    end

    # --- Helpers -----------------------------------------------------------

    def host
      "#{@app["name"]}.#{@config.apps_domain}"
    end

    # The password every version that may serve holds (DatabaseUse): the
    # live one, one a Waive or a repair would put back, one a pending
    # repair has yet to put back, and this deploy's own version when an
    # earlier delivery of its worker published it, read from the versions
    # themselves. Never the function's unqualified configuration, which a
    # deploy without a database that failed its health check may have left
    # with no DATABASE_URL. nil when none uses the database: only then is
    # the login given a new one.
    def current_password(app)
      url = DatabaseUse.urls(@deps, app, own: @deploy["version"]).first
      url && URI.parse(url).password
    end

    # HA-25: the app's function, always in the apps' subnets and security
    # group, with the app execution role, and no function URL or permission.
    def function_configuration
      environment = {
        "PORT" => @manifest["port"].to_s, "AWS_LWA_PORT" => @manifest["port"].to_s,
        "AWS_LWA_READINESS_CHECK_PATH" => @manifest["health_check_path"], "AWS_LWA_PASS_THROUGH_PATH" => "/events"
      }
      if @manifest["database"]
        login = AppDatabase.login(app_id)
        environment["DATABASE_URL"] = URI::Generic.build(
          scheme: "postgres", userinfo: "#{login}:#{@password}", host: @config.cluster_endpoint, port: 5432,
          path: "/#{login}", query: DATABASE_SSLMODE
        ).to_s
      end
      {
        function_name: function_name, role: @config.app_role_arn,
        image_uri: "#{@deps.registry.repository_uri(app_id)}@sha256:#{digest}",
        architectures: ["arm64"], memory_size: MEMORY, timeout: TIMEOUT, description: @deploy["deploy_id"],
        vpc_config: { subnet_ids: @config.app_subnet_ids, security_group_ids: [@config.app_security_group_id] },
        environment: environment
      }
    end

    # Set on the deploy while its worker publishes a version: the time by
    # which that worker has certainly stopped (Store::DEPLOY_STALE_SECONDS
    # from when it began), with the publication's owner (PUBLISHER), a
    # token of that one attempt. A Waive's removal waits for it to go
    # before it reads the versions to delete (Remover#run_deploy_removal).
    PUBLISHING = "publishing_until".freeze
    PUBLISHER = "publisher".freeze

    # The mark is written only while the deploy has not ended, its grant
    # is not revoked (Store#claim_publication) and no other attempt holds
    # it (none, or one past its time), so once a Waive has revoked the
    # grant no publication begins, and no two attempts publish at once.
    # Each version carries its deploy's ID as its description, so a version
    # whose publication answered nothing (a lost connection) is still
    # found by the deploy's removal (Remover#run_deploy_removal). The
    # version is recorded and the mark removed in one write, only by the
    # mark's owner, even though the deploy has failed meanwhile, so the
    # Waive deletes it. A publish that raised keeps its mark: Lambda may
    # still have made the version, and the removal looks for it again once
    # the mark has passed. The concurrency is reserved after the version is
    # recorded, on every run, so a retry that finds the version recorded
    # reserves it too.
    #
    # The version must run this deploy's image. Lambda publishes the
    # function's unpublished code, which another deploy of the app can
    # change at any moment, so the adapter binds the publication to its own
    # update and raises PublishConflict when another came in between; and
    # the version's resolved image is read back on every run, before
    # anything calls it. Either way the deploy fails and nothing switches,
    # so a receipt never names an image the app does not run.
    def publish_version
      record_version unless @deploy["version"]
      check_version_image!
      @deps.functions.reserve_concurrency(function_name, RESERVED_CONCURRENCY)
    end

    # A version already found running another image (guard_live_image!)
    # may be deleted by now, and is not read again. A version Lambda no
    # longer has is treated as one that runs another image: what it was
    # approved to run is not there.
    def check_version_image!
      message = IMAGE_MISMATCH
      unless @deploy[WRONG_IMAGE]
        found = version_image
        return if found == digest
        message = VERSION_MISSING if found == MISSING
        stop_serving_wrong_image! if @deploy["switched"]
      end
      raise DeployFailure.new("function_failed", message)
    end

    MISSING = :missing

    # The image the deploy's version runs, as Lambda resolved it, or
    # MISSING when Lambda no longer has the version.
    def version_image
      @deps.functions.image_digest(function_name, @deploy["version"])
    rescue VersionNotFound
      MISSING
    end

    # Recorded on a deploy whose version was found running another image,
    # whatever the app serves by then, so no restore ever puts it back
    # (Deployer.restorable_previous, Store#restore!). REPAIR is "pending"
    # until the route no longer names its version; every later delivery of
    # the deploy, and the hourly sweep through a teardown worker
    # (Jobs#sweep), tries the repair again until then.
    WRONG_IMAGE = "wrong_image".freeze
    REPAIR = "repair".freeze
    # Set once a switched deploy's version was read and runs its own
    # image, so the hourly sweep stops asking for the check.
    IMAGE_CHECKED = "image_checked".freeze

    # A switched web deploy with no receipt that still owns the live route
    # is checked on every run, before any fence: a newer grant or a Waive
    # that stops its receipt must not leave a wrong image serving, nor a
    # version Lambda no longer has (an address answering 502). One found
    # wrong before, a succeeded one included (Deployer.restorable_previous
    # finds the version a deploy replaced wrong), has its repair tried
    # again while it is pending. A failure here is logged and left to the
    # next delivery or the sweep; the receipt step checks again in any
    # case.
    def guard_live_image!
      return unless @deploy["switched"] && @deploy["version"]
      if @deploy[WRONG_IMAGE]
        # Each try is logged for the alarm, so one still pending alarms again.
        log_wrong_image(repair_wrong_image!) if @deploy[REPAIR] == "pending"
        return
      end
      return if @deploy["state"] == "succeeded"
      app = @store.app(app_id)
      return unless app && app["state"] == "live" && app["live_deploy_id"] == @deploy["deploy_id"]
      found = version_image
      if found == digest
        @deploy = @store.update_deploy(@deploy["deploy_id"], set: { IMAGE_CHECKED => true }) unless @deploy[IMAGE_CHECKED]
      else
        stop_serving_wrong_image!
        # Failed for what it is, before a fence could fail it as superseded.
        fail_deploy("function_failed", found == MISSING ? VERSION_MISSING : IMAGE_MISMATCH)
      end
    rescue StandardError => e
      @deps.log.call({ "event" => "deploy_image_check_failed", "deploy_id" => @deploy["deploy_id"], "error" => e.class.name })
    end

    # A deploy that switched onto a version running another image must not
    # leave it serving (HA-7). The mismatch is recorded first, with the
    # repair pending, and the alarm's line is logged whatever the repair
    # then does (deploy_wrong_image, with its outcome).
    def stop_serving_wrong_image!
      outcome = "pending"
      begin
        record_and_withdraw!
        outcome = repair_wrong_image!
      ensure
        log_wrong_image(outcome)
      end
    end

    # The mismatch, with its repair pending, and the withdrawal of the
    # route from the version, in one transaction, only while the app is
    # still live on this deploy (Store#withdraw_route! with mark): from
    # that write on, the wrong image no longer serves, whatever the restore
    # that follows meets. A transaction that is refused or meets another
    # is read again and tried again while the app is still live on this
    # deploy, WITHDRAW_TRIES times in all. When the app moved on, or every
    # try failed, the mismatch is recorded alone, with the repair pending:
    # the repair withdraws (with as many tries), and failing that, the
    # next delivery or the hourly sweep does (Jobs#image_check_due?).
    def record_and_withdraw!
      mark = { WRONG_IMAGE => true, REPAIR => "pending" }
      WITHDRAW_TRIES.times do
        app = @store.app(app_id)
        break unless app && live_on_this_deploy?(app)
        begin
          @store.withdraw_route!(app, @deploy, mark: mark)
          @deploy = @deploy.merge(mark)
          return
        rescue ConditionFailed, Busy
          next
        end
      end
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: mark)
    end

    WITHDRAW_TRIES = 3

    # The route withdrawn from this deploy's version while the app is
    # still live on it, WITHDRAW_TRIES times at most. Returns the app as
    # last read.
    def withdraw_while_live!(app)
      WITHDRAW_TRIES.times do
        return app unless live_on_this_deploy?(app)
        begin
          @store.withdraw_route!(app, @deploy)
        rescue ConditionFailed, Busy
          nil
        end
        app = @store.app(app_id)
      end
      app
    end

    def log_wrong_image(outcome)
      @deps.log.call({ "event" => "deploy_wrong_image", "deploy_id" => @deploy["deploy_id"], "app_id" => app_id,
                       "outcome" => outcome })
    end

    # The route is made safe first: while the app is still live on this
    # deploy, it is withdrawn, tried again on a conflict as
    # record_and_withdraw! does (withdraw_while_live!; that has usually
    # done it already). Once neither the app nor its route
    # names this version, the version is deleted, so a router that still
    # holds the old route finds it gone and reads the route again
    # (Router#call). Then, while the app is still reserved from that
    # withdrawal, the version this deploy replaced goes back
    # (Store#restore! with withdrawn), when Deployer.restorable_previous
    # allows it. An app a later deploy switched, or one being removed, is
    # not this deploy's to change ("changed"). Returns the outcome;
    # "pending" when the repair failed (a withdrawal that kept meeting
    # other transactions, a deletion of the version that failed, or a
    # restore that met another transaction): the deploy keeps its repair
    # pending, and the next delivery or the hourly sweep tries it again
    # (Jobs#image_check_due?). A pending restore or deletion leaves the
    # route withdrawn, never on this version.
    def repair_wrong_image!
      app = withdraw_while_live!(@store.app(app_id))
      raise Busy, "the app is still live on the version" if live_on_this_deploy?(app)
      delete_rejected_version!(app)
      outcome = restore_after_withdrawal!(app)
      @deploy = @store.update_deploy(@deploy["deploy_id"], remove: [REPAIR])
      self.class.retire_wrong_previous(@deps, @deploy)
      outcome
    rescue StandardError => e
      @deps.log.call({ "event" => "deploy_repair_failed", "deploy_id" => @deploy["deploy_id"], "error" => e.class.name })
      "pending"
    end

    def live_on_this_deploy?(app)
      app["state"] == "live" && app["live_deploy_id"] == @deploy["deploy_id"]
    end

    # "restored", "withdrawn" when nothing may go back (or what was to go
    # back changed meanwhile: retired, waived, found wrong), or "changed"
    # when the app is no longer reserved from this deploy's withdrawal. A
    # restore that meets another transaction raises Busy: the repair stays
    # pending.
    def restore_after_withdrawal!(app)
      return "changed" unless app["state"] == "reserved" && app[Store::WITHDRAWN_BY] == @deploy["deploy_id"]
      previous = self.class.restorable_previous(@deps, @deploy)
      return "withdrawn" unless previous
      @store.restore!(app, @deploy, previous, withdrawn: true)
      "restored"
    rescue ConditionFailed
      "withdrawn"
    end

    # Only once neither the app's record nor its route names the version.
    def delete_rejected_version!(app)
      version = @deploy["version"]
      route = @store.name(app["name"])
      return if app["live_version"] == version || (route && route["state"] == "live" && route["target"] == version)
      @deps.functions.delete_version(function_name, version)
    end

    # The deploy whose version this deploy replaced, when that version may
    # go back (this repair, or a Waive's, Remover#run_deploy_removal): its
    # deploy is known (for a record written before previous_deploy_id was
    # kept, the one deploy of the app that published the version), it was
    # not deleted (previous_retired), it was never found running another
    # image, its grant is there and not revoked (a Waive of it), and a web
    # app's version is still there and runs its approved digest. nil
    # otherwise. Store#restore! checks the records again in its
    # transaction.
    #
    # A version that is there but runs another image is recorded on its
    # deploy as found wrong, with its repair pending, as the deploy's own
    # check would record it: no restore ever puts it back, and once no
    # route names it, its repair deletes it (retire_wrong_previous), so a
    # router that cached the route to it before the switch stops invoking
    # it at once.
    def self.restorable_previous(deps, deploy)
      store = deps.store
      version = deploy["previous_version"]
      return nil if deploy["previous_retired"] || (version.nil? && deploy["previous_site_prefix"].nil?)
      previous_id = previous_id(store, deploy)
      previous = previous_id && store.deploy(previous_id)
      return nil unless previous && previous["app_id"] == deploy["app_id"] && !previous[WRONG_IMAGE]
      grant = store.grant(previous["grant_id"])
      return nil if grant.nil? || grant["revoked"]
      if version
        approved = deploy["previous_digest"]
        return nil unless approved && previous.values_at("image_digest", "version") == [approved, version]
        unless deps.functions.image_digest(function_name(deploy["app_id"]), version) == approved
          store.update_deploy(previous_id, set: { WRONG_IMAGE => true, REPAIR => "pending" }, condition: { exists: true })
          return nil
        end
      end
      previous
    rescue VersionNotFound
      nil
    end

    # The deploy whose version this deploy replaced: previous_deploy_id,
    # or for a record written before that was kept, the one deploy of the
    # app that published the version.
    def self.previous_id(store, deploy)
      deploy["previous_deploy_id"] || legacy_previous_id(store, deploy)
    end

    # The one deploy of the app that published the version, or nil when
    # none or several did.
    def self.legacy_previous_id(store, deploy)
      return nil unless deploy["previous_version"]
      found = store.all_deploys.select do |item|
        item["app_id"] == deploy["app_id"] && item["version"] == deploy["previous_version"] && item["deploy_id"] != deploy["deploy_id"]
      end
      found.one? ? found.first["deploy_id"] : nil
    end

    PUBLISH_CONFLICT = "another deploy changed the function before its version was published".freeze
    IMAGE_MISMATCH = "the published version runs another image".freeze
    VERSION_MISSING = "the published version is no longer there".freeze

    def record_version
      raise DeployFailure, "database_failed" if @manifest["database"] && @password.nil?
      owner = SecureRandom.uuid
      begin
        @store.claim_publication(@deploy, set: { PUBLISHING => Time3339.format(@deps.now + Store::DEPLOY_STALE_SECONDS),
                                                 PUBLISHER => owner },
                                          condition: { not_in: { "state" => FINISHED },
                                                       below: { PUBLISHING => Time3339.format(@deps.now) } })
      rescue ConditionFailed
        read = @store.deploy(@deploy["deploy_id"])
        if FINISHED.include?(read["state"]) || @store.grant(@deploy["grant_id"])&.fetch("revoked", nil)
          raise DeployFailure.new("superseded", "the deploy ended before its version was published")
        end
        raise DuplicateWorker
      end
      version = begin
        own_resource!(:function, -> { @deps.functions.function_exists?(function_name) }) do
          @deps.functions.publish(function_configuration)
        end
      rescue PublishConflict
        # No version was made, so the mark goes now: a Waive need not wait
        # for it to pass.
        begin
          @deploy = @store.update_deploy(@deploy["deploy_id"], remove: [PUBLISHING, PUBLISHER],
                                                               condition: { equals: { PUBLISHER => owner } })
        rescue ConditionFailed
          nil
        end
        raise DeployFailure.new("function_failed", PUBLISH_CONFLICT)
      end
      begin
        @deploy = @store.update_deploy(@deploy["deploy_id"], set: { "version" => version }, remove: [PUBLISHING, PUBLISHER],
                                                             condition: { equals: { PUBLISHER => owner } })
      rescue ConditionFailed
        # The mark outlived its time and another attempt holds it: that
        # one goes on, and the deploy's removal finds this version by its
        # description.
        raise DuplicateWorker
      end
    end

    # The site unpacker function copies the files and checks the site's caps
    # (SiteUnpacker); this worker never reads a layer itself.
    #
    # The unpacker runs on its own and may go on writing after this worker
    # stopped waiting for it (a lost connection), up to its timeout. So
    # before it is asked, a record says an unpack of this deploy may be
    # writing and by when it has certainly ended; the record is written
    # only while the app is not being removed, and a removal ends only
    # after every such record (Remover#clear_site). An answer, of any
    # kind, means the unpacker has ended, and the record goes; with no
    # answer it stays, until the unpacker's timeout from now. The record is
    # this request's own: a second delivery of the same deploy asks an
    # unpacker of its own, and neither's answer ends the other's record.
    def unpack_site
      return if @deploy["site_prefix"]
      prefix = self.class.site_prefix(@deploy)
      unpack, ends_by = begin_unpack
      begin
        throttled = false
        begin
          result = @deps.functions.invoke(@config.unpack_function_name, nil,
                                          { "app_id" => app_id, "image_digest" => digest, "prefix" => prefix }, timeout: UNPACK_WAIT)
        rescue InvokeThrottled
          # Never ran, so asked once more after a short pause.
          raise if throttled
          throttled = true
          @deps.sleeper.call(self.class.throttle_pause(@deps.random))
          retry
        end
      rescue InvokeTimeout => e
        # Never later than the record already says.
        ends_by = [ends_by, @deps.now + UNPACKER_TIMEOUT + UNPACK_MARGIN].min
        @store.shorten_unpack(app_id, unpack, Time3339.format(ends_by))
        unpack_failed(e)
        raise
      end
      @store.end_unpack(app_id, unpack)
      raise DeployFailure, "function_failed" if result[:function_error]
      answer = JSON.parse(result[:payload].to_s)
      if (failure = answer["failure"])
        code = UNPACK_FAILURES.include?(failure["code"]) ? failure["code"] : "function_failed"
        raise DeployFailure.new(code, failure["message"].to_s)
      end
      @deploy = @store.update_deploy(@deploy["deploy_id"], set: { "site_prefix" => prefix })
    rescue InvokeTimeout, JSON::ParserError
      raise DeployFailure, "function_failed"
    end

    # The deploy fails as function_failed either way, and neither shows in
    # the unpacker's own Errors: a throttled invoke never ran it, and one
    # whose answer never came (a lost connection) may still be running. So
    # each is logged, for the alarm on it (infra/hosted-apps/alarms.yaml).
    def unpack_failed(error)
      @deps.log.call({ "event" => "site_unpack_failed", "deploy_id" => @deploy["deploy_id"],
                       "reason" => error.is_a?(InvokeThrottled) ? "throttled" : "no_answer", "error" => error.message })
    end

    # Returns the record's ID and the time by which the unpacker about to
    # be asked has ended, whatever happens: the whole wait for it, its
    # timeout and the margin.
    def begin_unpack
      ends_by = @deps.now + UNPACK_WAIT + UNPACKER_TIMEOUT + UNPACK_MARGIN
      request = @deps.random.bytes(8).unpack1("H*")
      [@store.begin_unpack(app_id, @deploy["deploy_id"], @deploy["grant_id"], Time3339.format(ends_by), request), ends_by]
    rescue ConditionFailed
      fence!
      raise DeployFailure, "app_removed"
    end

    def invoke(payload, timeout: TIMEOUT)
      @deps.functions.invoke(function_name, @deploy["version"], payload, timeout: timeout)
    rescue InvokeTimeout
      nil
    end

    # A 2xx answer to an HTTP event.
    def answered_ok?(payload)
      response = AppEvents.response(payload)
      !response.nil? && (200..299).cover?(response[:status])
    end

    # A deploy whose receipt was stored is succeeded whatever went wrong
    # afterwards, or in the answer to that very write, so "failed" is
    # written only over a deploy that has not ended; one that has is read
    # again and returned as it is.
    def fail_deploy(code, message, unswitched: false)
      @deploy = @store.fail_deploy(@deploy["deploy_id"], set: {
                                     "state" => "failed", "failure" => { "code" => code, "message" => message },
                                     "finished_at" => Time3339.format(@deps.now)
                                   }, unswitched: unswitched)
    end
  end
end
