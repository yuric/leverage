module Hosting
  # Takes an app down (Remove app, Take down, a teardown) or only what one
  # deploy made (Waive, HA-11). The route goes first, so nothing answers
  # while the rest is removed; every step is safe to repeat (HA-24).
  class Remover
    # A removal waits for the app's site unpackers, asking again every
    # UNPACK_POLL seconds, for at most UNPACK_PATIENCE in one run: above
    # the unpacker's timeout and margin, so an unpacker whose answer never
    # came is waited out in one run, and under the teardown worker's 900
    # seconds.
    UNPACK_POLL = 5
    UNPACK_PATIENCE = 660

    def initialize(deps)
      @deps = deps
      @store = deps.store
    end

    # The teardown worker's timeout (service.yaml). A removal that has not
    # ended this long after its worker was last started is started again
    # by the next Remove app, Take down or Waive: Lambda's retries of the
    # worker may all have failed, and nothing else would ever end it. The
    # helper repeats its call every 2 seconds, so a younger removal is left
    # to its worker. Every step is safe to repeat, also beside a worker
    # that is still running.
    RESTART_AFTER = 900

    # Marks the app removing and hands the work to the teardown worker.
    def start(app)
      return app if app["state"] == "removed"
      if app["state"] == "removing"
        return app unless restart_due?(app["removal_started_at"])
        # Only one of several calls at once starts the worker again.
        app = @store.update_app(app["app_id"], set: { "removal_started_at" => Time3339.format(@deps.now) },
                                               condition: { equals: { "state" => "removing",
                                                                      "removal_started_at" => app["removal_started_at"] } })
        @deps.log.call({ "event" => "removal_restarted", "app_id" => app["app_id"] })
      else
        app = @store.update_app(app["app_id"], set: { "state" => "removing", "removal_started_at" => Time3339.format(@deps.now) },
                                               condition: { not_in: { "state" => %w[removed removing] } })
      end
      @deps.functions.invoke_async(@deps.config.teardown_function_name, { "remove_app" => app["app_id"] })
      app
    rescue ConditionFailed
      @store.app(app["app_id"])
    end

    # The teardown worker's part: every step, in order. Two runs at once
    # (the teardown worker's and a deploy worker's, Deployer#finish_removal!)
    # are safe: a run never takes an app back from removed, and only the
    # one that marks it removed gives its place back.
    #
    # sweep: for a caller that made something of the app after the
    # removal began (the deploy worker). If the removal has already ended
    # when this run looks, by another run whose deletes may all have come
    # before that was made, this run clears what the app still holds
    # instead of returning with nothing done.
    def run(app_id, sweep: false)
      app = @store.app(app_id)
      return app if app.nil?
      return swept(app, sweep) if app["state"] == "removed"
      unless app["state"] == "removing"
        begin
          app = @store.update_app(app_id, set: { "state" => "removing" }, condition: { not_in: { "state" => %w[removed] } })
        rescue ConditionFailed
          return swept(@store.app(app_id), sweep)
        end
      end
      @store.update_name(app["name"], set: { "state" => "removed", "shared" => false })
      clear(app)
      @store.delete_figures(app_id)
      begin
        app = @store.update_app(app_id, set: { "state" => "removed", "shared" => false, "removed_at" => Time3339.format(@deps.now) },
                                        condition: { equals: { "state" => "removing" } })
        # Only the call that moved the app to removed gives its place back.
        @store.release_place(app["account_id"])
      rescue ConditionFailed
        app = @store.app(app_id)
      end
      app
    end

    # A removed app, cleared once more if asked.
    def swept(app, sweep)
      clear(app) if sweep
      app
    end

    # What an app holds outside the records: its function (with its
    # versions and reserved concurrency), its database and login, its
    # repository and its site files. Only for an app marked removing or
    # removed, whose route is already retired (run does both first). Each
    # delete is safe to repeat, so a deploy that made one of them after the
    # removal's own pass can clear it (Deployer#finish_removal!).
    def clear(app)
      app_id = app["app_id"]
      @deps.functions.delete_function(Deployer.function_name(app_id))
      AppDatabase.new(@deps.database).drop!(app_id) if app["stack"] == "web_app"
      @deps.registry.delete_repository(app_id)
      clear_site(app_id)
    end

    # The site's files. The site unpacker writes them on its own and may
    # still be writing after its deploy has failed, so deleting once is not
    # enough. No unpack begins once the app is marked (Store#begin_unpack),
    # and the records are read after the mark, so they name every unpacker
    # there can be: with none, one delete is the last word; otherwise the
    # files are deleted again once every recorded unpacker has ended (its
    # deploy worker removed the record, or its time has passed), and only
    # then does the removal go on. A wait longer than UNPACK_PATIENCE
    # raises, the app stays removing, and the next run goes on waiting.
    def clear_site(app_id)
      prefix = "sites/#{app_id}/"
      recorded = @store.unpacks(app_id)
      @deps.sites.delete_prefix(prefix)
      return if recorded.empty?
      wait_for_unpackers(app_id)
      @deps.sites.delete_prefix(prefix)
      @store.unpacks(app_id).each { |unpack| @store.end_unpack(app_id, unpack["unpack_id"]) }
    end

    def wait_for_unpackers(app_id)
      waited = 0
      while @store.unpacks(app_id).any? { |unpack| Time.iso8601(unpack["until"]) > @deps.now }
        raise RemovalUnfinished, "a site unpacker of #{app_id} may still be writing" if waited >= UNPACK_PATIENCE
        @deps.sleeper.call(UNPACK_POLL)
        waited += UNPACK_POLL
      end
    end

    # Waive of a started deploy. Returns {scope: "app"} when the whole app
    # must go: it never went live, or the deploy is what is live and the
    # app was not live before it. Otherwise {scope: "deploy", done:, app:}:
    # only what that deploy made goes, by the teardown worker
    # (run_deploy_removal), and the earlier live version, its route and its
    # database stay (HA-11). When the deploy switched and then failed, so
    # that it is what answers, the worker first puts the earlier version
    # back (restore_previous!).
    def remove_deploy(app, grant)
      return { scope: "app" } unless app["state"] == "live"
      deploy = grant["deploy_id"] && @store.deploy(grant["deploy_id"])
      return { scope: "app" } if deploy && deploy["deploy_id"] == app["live_deploy_id"] && deploy["previous_deploy_id"].nil?

      start_deploy_removal(grant)
      { scope: "deploy", done: grant["removal"] == "done", app: @store.app(app["app_id"]) }
    end

    # Hands a Waive's removal to the teardown worker, once; and again when
    # it is still running RESTART_AFTER after its worker was started (the
    # next Waive, or the hourly sweep). Only one of several calls at once
    # starts it.
    def start_deploy_removal(grant)
      running = grant["removal"] == "running"
      return if grant["removal"] == "done" || (running && !restart_due?(grant["removal_started_at"]))
      @store.update_grant(grant["grant_id"], set: { "removal" => "running", "removal_started_at" => Time3339.format(@deps.now) },
                                             condition: { equals: { "removal" => grant["removal"],
                                                                    "removal_started_at" => grant["removal_started_at"] } })
      @deps.log.call({ "event" => "removal_restarted", "grant_id" => grant["grant_id"] }) if running
      @deps.functions.invoke_async(@deps.config.teardown_function_name, { "remove_deploy" => grant["grant_id"] })
    rescue ConditionFailed
      nil
    end

    # The teardown worker's part of a Waive. What the deploy published is
    # deleted only once no router can still route to it: after the pause a
    # redeploy's cleanup takes too, when it was ever switched to. Every
    # step is safe to repeat; a site's files the edge may still serve
    # raise, and the removal stays running for a later try.
    def run_deploy_removal(grant_id)
      grant = @store.grant(grant_id)
      app = grant && @store.app(grant["app_id"])
      return unless app && grant["removal"] == "running"
      deploy = grant["deploy_id"] && @store.deploy(grant["deploy_id"])
      if deploy
        if deploy["deploy_id"] == app["live_deploy_id"] && deploy["previous_deploy_id"]
          app = restore_previous!(app, deploy)
        end
        if deploy["deploy_id"] != app["live_deploy_id"]
          @deps.sleeper.call(Deployer.cleanup_pause) if deploy["switched"]
          app = @store.app(app["app_id"])
          version = deploy["version"]
          if version && version != app["live_version"]
            @deps.functions.delete_version(Deployer.function_name(app["app_id"]), version)
          end
          prefix = deploy["site_prefix"]
          if prefix && prefix != app["live_site_prefix"] && !EdgeSites.delete_retired(@deps, app["name"], prefix)
            raise RemovalUnfinished, "the edge may still serve #{prefix}"
          end
        end
      end
      Images.delete_unused(@deps, app["app_id"], grant["image_digest"])
      @store.update_grant(grant_id, set: { "removal" => "done" })
    end

    # A Waive of a deploy that switched and then failed, when the app was
    # live before it (HA-11): the route, then the app's live fields, go
    # back to the version that was live before, each only while the app is
    # still live on this deploy, so a later deploy's switch is never
    # undone. That version, its image and files are still there: only a
    # deploy that succeeded deletes what it replaced. A retry finds the
    # route already moved and writes the app alone. Returns the app.
    def restore_previous!(app, deploy)
      static = app["stack"] == "static_site"
      target = static ? deploy["site_prefix"] : deploy["version"]
      previous = static ? deploy["previous_site_prefix"] : deploy["previous_version"]
      entry = @store.name(app["name"])
      if entry && entry["target"] == target
        @store.update_name(app["name"], set: { "target" => previous },
                                        condition: { equals: { "app_id" => app["app_id"], "state" => "live", "target" => target } })
      end
      app = @store.update_app(app["app_id"], set: {
                                "live_version" => static ? nil : previous, "live_site_prefix" => static ? previous : nil,
                                "live_digest" => deploy["previous_digest"], "live_deploy_id" => deploy["previous_deploy_id"],
                                "deployed_at" => deploy["previous_deployed_at"], "manifest" => deploy["previous_manifest"]
                              }, condition: { equals: { "state" => "live", "live_deploy_id" => deploy["deploy_id"] } })
      @deps.log.call({ "event" => "deploy_restored", "deploy_id" => deploy["deploy_id"], "app_id" => app["app_id"] })
      app
    rescue ConditionFailed
      @store.app(app["app_id"])
    end

    private

    # A removal started before removal_started_at was recorded is due.
    def restart_due?(started_at)
      started_at.nil? || @deps.now - Time.iso8601(started_at) > RESTART_AFTER
    end
  end

  # An account deletion's teardown (HA-24, FR-185): the account is marked
  # first, which refuses grants and stops deploys, then each app goes.
  class Teardown
    def initialize(deps)
      @deps = deps
      @store = deps.store
    end

    def mark(account_id)
      account = @store.account(account_id)
      unless account["state"] == "torn_down"
        @store.mark_account(account_id, "tearing_down")
        @store.names_for_account(account_id).each do |entry|
          @store.update_name(entry["name"], set: { "account_state" => "tearing_down" })
        end
        if apps_left(account_id).zero?
          @store.mark_account(account_id, "torn_down")
        else
          @deps.functions.invoke_async(@deps.config.teardown_function_name, { "teardown_account" => account_id })
        end
      end
      progress(account_id)
    end

    def run(account_id)
      remover = Remover.new(@deps)
      @store.apps_for_account(account_id).each { |app| remover.run(app["app_id"]) }
      settle(account_id)
      progress(account_id)
    end

    # Marks a teardown ended once no app of the account is left.
    def settle(account_id)
      @store.mark_account(account_id, "torn_down") if apps_left(account_id).zero?
    end

    def progress(account_id)
      left = apps_left(account_id)
      state = @store.account(account_id)["state"]
      { "account_id" => account_id, "state" => left.zero? && state != "active" ? state : "tearing_down", "apps_left" => left }
    end

    private

    def apps_left(account_id)
      @store.apps_for_account(account_id).count { |app| app["state"] != "removed" }
    end
  end
end
