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

    # A whole-app removal chosen from an app record that has changed since
    # (Remover#start with as_read): the caller chooses again.
    class Changed < StandardError; end

    # Marks the app removing and hands the work to the teardown worker.
    # as_read: the app as read when a Waive chose to remove the whole app
    # (remove_deploy); the mark is written only while the app's state and
    # live deploy are still those, and Changed is raised otherwise, so a
    # deploy that went live meanwhile is never taken with it. The grant
    # that made the app's function must be the one read too
    # (Store::RESOURCE_GRANTS and RESOURCE_ATTEMPTS: an attempt is written
    # before the function is made), and so must the makers of the login
    # and the database (Store::MAKERS, each recorded under the lease before
    # it is made), so a login or database another grant's deploy began
    # making after the read is never dropped with it; and the app's newest
    # grant, so one issued after the read keeps the app.
    def start(app, as_read: nil)
      return app if app["state"] == "removed"
      if app["state"] == "removing"
        return app unless restart_due?(app["removal_started_at"])
        # Only one of several calls at once starts the worker again.
        app = @store.update_app(app["app_id"], set: { "removal_started_at" => Time3339.format(@deps.now) },
                                               condition: { equals: { "state" => "removing",
                                                                      "removal_started_at" => app["removal_started_at"] } })
        @deps.log.call({ "event" => "removal_restarted", "app_id" => app["app_id"] })
      else
        condition = { not_in: { "state" => %w[removed removing] } }
        if as_read
          condition[:equals] = { "state" => as_read["state"], "live_deploy_id" => as_read["live_deploy_id"],
                                 "latest_grant_id" => as_read["latest_grant_id"] }
          (Store::RESOURCE_GRANTS.values + Store::RESOURCE_CONFIRMED.values + Store::RESOURCE_ATTEMPTS.values +
           Store::MAKERS.values).each do |attribute|
            condition[:equals][attribute] = as_read[attribute]
          end
        end
        app = @store.update_app(app["app_id"], set: { "state" => "removing", "removal_started_at" => Time3339.format(@deps.now) },
                                               condition: condition)
      end
      @deps.functions.invoke_async(@deps.config.teardown_function_name, { "remove_app" => app["app_id"] })
      app
    rescue ConditionFailed
      fresh = @store.app(app["app_id"])
      raise Changed if as_read && !%w[removing removed].include?(fresh["state"])
      fresh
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
      # Only the write that moves the app to removed gives its places back,
      # in the same transaction (Store#finish_removal). One refused because
      # the app's web place mark changed meanwhile (the hourly mend) is
      # made again from the app as it now is.
      2.times do
        app = @store.app(app_id)
        break unless app["state"] == "removing"
        begin
          @store.finish_removal(app, removed_at: Time3339.format(@deps.now))
          break
        rescue ConditionFailed
          next
        end
      end
      @store.app(app_id)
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
      drop_database!(app_id) if app["stack"] == "web_app"
      clear_repository(app_id)
      clear_site(app_id)
    end

    # The app's database and login, under its database lease (DatabaseLease):
    # a deploy that holds the lease stops at its next statement once it
    # sees the app removing, and one that paused and lost it runs nothing
    # more. A lease another holder keeps past PATIENCE, or a CREATE
    # DATABASE that may still land (landed!), leaves the removal
    # unfinished, for the next run.
    def drop_database!(app_id)
      wait_for_making(app_id)
      DatabaseLease.hold(@deps, app_id, "remove #{app_id}") do |lease|
        landed!(lease)
        AppDatabase.new(@deps.database, log: @deps.log).drop!(app_id, lease: lease)
        Store::MAKERS.each do |resource, attribute|
          maker = lease.app[attribute]
          lease.clear_maker(resource, maker) if maker
        end
        lease.record_full(false) if lease.app["database_full"] == true
      end
    rescue DatabaseLease::Held, DatabaseLease::Lost, AppDatabase::Fenced => e
      raise RemovalUnfinished, e.message
    end

    # Waits until no CREATE DATABASE a deploy worker of the app sent may
    # still land (Store::DATABASE_MAKING_UNTIL): its worker died, or the
    # statement's answer never came. Past UNPACK_PATIENCE it raises, and
    # the removal stays running for a later try.
    def wait_for_making(app_id)
      in_flight = lambda do
        mark = @store.app(app_id).to_h[Store::DATABASE_MAKING_UNTIL]
        mark ? [{ "until" => Time3339.format(Time.at(mark).utc) }] : []
      end
      wait_until_ended(in_flight, "a deploy worker of #{app_id} may still be making its database")
    end

    # Under the lease, before a removal drops what is left and is done:
    # no CREATE DATABASE may still land. The mark is written only under
    # the lease, before the statement is sent, so a worker that had not
    # written it when this holder took the lease never sends one.
    def landed!(lease)
      raise RemovalUnfinished, "a deploy worker of #{lease.app_id} may still be making its database" if lease.making_may_land?
    end

    # The image repository. A push grant makes it (ControlApi#push_grant),
    # and may be making it when the app is marked, so it is deleted once
    # more after every grant recorded in flight has ended, as for the
    # site's files: no grant begins making it once the app is marked
    # (Store#begin_repository_use).
    def clear_repository(app_id)
      recorded = @store.repository_uses(app_id).select { |use| Time.iso8601(use["until"]) > @deps.now }
      @deps.registry.delete_repository(app_id)
      return if recorded.empty?
      wait_until_ended(-> { @store.repository_uses(app_id) }, "a push grant of #{app_id} may still make its repository")
      @deps.registry.delete_repository(app_id)
      @store.repository_uses(app_id).each { |use| @store.end_repository_use(app_id, use["use_id"]) }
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
      wait_until_ended(-> { @store.unpacks(app_id) }, "a site unpacker of #{app_id} may still be writing")
    end

    # Waits until no record read has an "until" still to come.
    def wait_until_ended(records, what)
      waited = 0
      while records.call.any? { |record| Time.iso8601(record["until"]) > @deps.now }
        raise RemovalUnfinished, what if waited >= UNPACK_PATIENCE
        @deps.sleeper.call(UNPACK_POLL)
        waited += UNPACK_POLL
      end
    end

    # Waive of a started deploy. Returns {scope: "app"} when the whole app
    # must go: it never went live, or the deploy is what is live and the
    # app was not live before it. Otherwise {scope: "deploy", done:, app:}:
    # only what that deploy made goes, by the teardown worker
    # (run_deploy_removal), and the earlier live version, its route and its
    # database stay (HA-11). When the deploy is what answers (it switched,
    # then failed, or its receipt was refused on the Mac), the worker
    # first puts the earlier version back (Store#restore!).
    #
    # The Waive revokes the deploy's grant first, and fails the deploy if
    # it has not ended: a worker still queued or running can then neither
    # switch (Store#switch! checks the grant) nor store a receipt.
    #
    # A live deploy whose earlier version cannot be put back must not take
    # the whole app with it: one that records a replaced version but not
    # the deploy it belonged to (a record written before that field), or
    # whose replaced version a later deploy's cleanup deleted
    # (previous_retired). Nothing goes, and the answer is done.
    #
    # An app whose route was withdrawn after an earlier deploy had gone
    # live (Store::LIVE_BEFORE) is not one that never went live: its
    # function and database are not the waived deploy's alone, so only
    # what that deploy made goes; a deploy live on such an app with
    # nothing to put back has its route withdrawn (run_deploy_removal).
    #
    # Nor does an app whose function another grant owns or claims
    # (Store.owner, Store.claim), or whose login or database another grant
    # made (Store::MAKERS; Store#other_grants_with_resources): a Waive
    # takes only what its own grant made, so one of a grant that made
    # nothing takes nothing of the app's. Nor one that has a newer grant:
    # its deploy may already have reused the function and the database
    # this grant's deploy made, and migrated (ADR 0035, item 8). A grant
    # whose own Waive is done counts for neither: it uses nothing more, so
    # the Waive of the last grant of an app that never went live takes
    # the whole app, with whatever the earlier Waives had to keep. The
    # whole app's mark is written only while those records and the app's
    # newest grant are still as read (start).
    def remove_deploy(app, grant)
      live_before = app[Store::LIVE_BEFORE] == true
      kept = live_before || others_use?(app, grant["grant_id"])
      return { scope: "app" } unless app["state"] == "live" || kept
      deploy = grant["deploy_id"] && @store.deploy(grant["deploy_id"])
      if deploy && deploy["deploy_id"] == app["live_deploy_id"]
        replaced = deploy.values_at("previous_version", "previous_digest", "previous_site_prefix").any?
        first = deploy["previous_deploy_id"].nil? && !replaced
        return { scope: "app" } if first && !kept
        if !first && (deploy["previous_deploy_id"].nil? || deploy["previous_retired"])
          @deps.log.call({ "event" => "deploy_restore_unknown", "deploy_id" => deploy["deploy_id"] })
          return { scope: "deploy", done: true, app: app }
        end
      end

      revoke!(grant, deploy)
      start_deploy_removal(@store.grant(grant["grant_id"]))
      { scope: "deploy", done: @store.grant(grant["grant_id"])["removal"] == "done", app: @store.app(app["app_id"]) }
    end

    # Whether a grant other than grant_id still has a part in the app:
    # the app's newest grant, one that owns, claims or made something of
    # it, or the one whose deploy was live until its route was withdrawn
    # (Store::WITHDRAWN_BY: a first deploy found running another image,
    # with nothing to put back, leaves the app reserved and its users'
    # data in the database), unless its own Waive is done.
    def others_use?(app, grant_id)
      withdrawn = app[Store::WITHDRAWN_BY] && @store.deploy(app[Store::WITHDRAWN_BY])
      others = [app["latest_grant_id"], withdrawn && withdrawn["grant_id"]].compact - [grant_id] +
               @store.other_grants_with_resources(app, grant_id)
      others.uniq.any? { |other| !waived?(other) }
    end

    # A grant whose Waive has revoked it and finished its removal.
    def waived?(grant_id)
      grant = @store.grant(grant_id)
      !grant.nil? && grant["revoked"] == true && grant["removal"] == "done"
    end

    def revoke!(grant, deploy)
      @store.revoke_grant(grant["grant_id"]) unless grant["revoked"]
      return unless deploy && Store::UNFINISHED.include?(deploy["state"])
      @store.fail_deploy(deploy["deploy_id"], set: {
                           "state" => "failed", "failure" => { "code" => "superseded", "message" => "the deploy was waived" },
                           "finished_at" => Time3339.format(@deps.now)
                         })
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
    # redeploy's cleanup takes too, when it was ever switched to. When the
    # waived deploy is what the live one replaced, the live one is marked
    # first (previous_retired): a Waive of it then keeps it rather than put
    # back what the owner waived. Every step is safe to repeat; a site's
    # files the edge may still serve raise, and the removal stays running
    # for a later try.
    #
    # The deploy's worker may still be making its version or its files
    # when the Waive failed the deploy: it records them afterwards. So the
    # removal first waits until no such work may still land
    # (wait_for_deploy_work), then reads the deploy again; a static
    # deploy's files are deleted under the deploy's own prefix, recorded or
    # not, since an unpacker that never answered may have written them.
    def run_deploy_removal(grant_id)
      grant = @store.grant(grant_id)
      app = grant && @store.app(grant["app_id"])
      return unless app && grant["removal"] == "running"
      deploy = grant["deploy_id"] && @store.deploy(grant["deploy_id"])
      if deploy
        wait_for_deploy_work(app["app_id"], deploy["deploy_id"])
        deploy = @store.deploy(deploy["deploy_id"])
        app = restore_previous!(app, deploy) if deploy["deploy_id"] == app["live_deploy_id"] && app["state"] == "live"
        if deploy["deploy_id"] != app["live_deploy_id"]
          @deps.sleeper.call(Deployer.cleanup_pause) if deploy["switched"]
          app = @store.app(app["app_id"])
          live = app["live_deploy_id"] && @store.deploy(app["live_deploy_id"])
          retire_waived!(app, live) if live && live["previous_deploy_id"] == deploy["deploy_id"]
          delete_versions!(app, deploy)
          # A publication whose answer was lost keeps its mark; once it has
          # passed, Lambda is asked again for the deploy's versions.
          wait_for_publication(deploy["deploy_id"])
          delete_versions!(app, @store.deploy(deploy["deploy_id"]))
          prefix = deploy["site_prefix"] || (grant.dig("manifest", "stack") == "static_site" && Deployer.site_prefix(deploy))
          if prefix && prefix != app["live_site_prefix"] && !EdgeSites.delete_retired(@deps, app["name"], prefix)
            raise RemovalUnfinished, "the edge may still serve #{prefix}"
          end
          delete_image!(app, grant)
        end
      else
        delete_image!(app, grant)
      end
      finish_deploy_removal!(grant, deploy)
      take_app_with_its_last_grant(grant_id)
    end

    # The choice remove_deploy made, made again now that this Waive's
    # removal is done: two Waives of an app that never went live, each
    # begun while the other grant still had its part in the app, both
    # took their deploy only. Once the last of them is done, no grant
    # has a part in the app any more, and the whole app goes, as it does
    # when the second Waive begins after the first has ended. Written
    # only while the app is still as read (start).
    def take_app_with_its_last_grant(grant_id)
      app = @store.app(@store.grant(grant_id)["app_id"])
      return unless app["state"] == "reserved" && app[Store::LIVE_BEFORE] != true && !others_use?(app, grant_id)
      start(app, as_read: app)
    rescue Changed
      nil
    end

    # The Waive's removal is done only under the app's database lease
    # (DatabaseLease; ADR 0035) on a web app, written in one transaction
    # with the check that the lease is still this run's
    # (Store#finish_deploy_removal). The grant was revoked before the
    # lease was taken, and a deploy worker asks for its grant's revocation
    # under the lease before anything it makes (Deployer#step_database),
    # so once this run holds the lease and has raised the database's fence,
    # no worker of the waived deploy can make anything more: a paused one's
    # fenced statements meet the fence, and it sends no CREATE DATABASE
    # without the mark this run looks for (landed!). A second delivery of
    # the same removal, or a run whose lease ran out, finds the lease
    # another's and stays unfinished, for the next run.
    def finish_deploy_removal!(grant, deploy)
      grant_id = grant["grant_id"]
      app = @store.app(grant["app_id"])
      return @store.update_grant(grant_id, set: { "removal" => "done" }) unless app["stack"] == "web_app"
      wait_for_making(app["app_id"])
      DatabaseLease.hold(@deps, app["app_id"], "waive #{grant_id}") do |lease|
        landed!(lease)
        settle_database!(lease, grant_id)
        @store.finish_deploy_removal(grant_id, app["app_id"], lease.holder, lease.token)
      end
    rescue DatabaseLease::Held, DatabaseLease::Lost, AppDatabase::Fenced, ConditionFailed, EnvironmentUnreadable => e
      raise RemovalUnfinished, e.message
    end

    # Under the lease: what a stopped drop or an unpublished making left
    # goes in every case. Then the database, and the login, each go only
    # when this grant's deploy worker made it (Store::DATABASE_MAKER,
    # Store::LOGIN_MAKER, each recorded under the lease by the worker
    # that found it not there), or a grant whose own Waive is done and
    # had to keep it, and nothing uses or may come to use it
    # (DatabaseUse.used?): no version that may serve, live, to be put
    # back or waiting for a repair to put it back, holds a DATABASE_URL,
    # and no newer grant asks for a database. So what a Waive kept for a
    # consumer goes at the Waive that ends its last consumer. The app
    # need not be live: on one that never went live, a database this
    # grant made beside a login another grant made goes, and that login
    # stays while its grant is not waived. The login goes only once no
    # database is left. What a grant not waived made is never dropped
    # here. And nothing is dropped once a deploy whose version uses the
    # database has gone live (Store::DATABASE_ADOPTED): what the app's
    # users stored is the app's, whoever made the database and whether
    # or not any version still uses it, and goes only with the app.
    def settle_database!(lease, grant_id)
      app = lease.app
      app_id = app["app_id"]
      database = AppDatabase.new(@deps.database, log: @deps.log)
      database.drop_leftovers!(app_id, lease: lease)
      made = Store::MAKERS.keys.to_h { |resource| [resource, app[Store::MAKERS.fetch(resource)]] }
                          .select { |_resource, maker| maker && (maker == grant_id || waived?(maker)) }
      return if made.empty?
      reason = if app[Store::DATABASE_ADOPTED] == true then "adopted"
               elsif DatabaseUse.used?(@deps, app, grant_id) then "in_use"
               end
      if reason
        @deps.log.call({ "event" => "waived_database_kept", "grant_id" => grant_id, "app_id" => app_id, "reason" => reason })
        return
      end
      if made.key?(:database)
        database.drop_database!(app_id, lease: lease)
        lease.clear_maker(:database, made.fetch(:database))
        @deps.log.call({ "event" => "waived_database_dropped", "grant_id" => grant_id, "app_id" => app_id, "resource" => "database" })
      end
      return unless made.key?(:login) && !database.database?(app_id)
      database.drop_login!(app_id, lease: lease)
      lease.clear_maker(:login, made.fetch(:login))
      @deps.log.call({ "event" => "waived_database_dropped", "grant_id" => grant_id, "app_id" => app_id, "resource" => "login" })
    end

    # Waits until no site unpacker of the deploy may be writing
    # (Store#unpacks). None can begin once the deploy has failed and its
    # grant is revoked, which the Waive did first. Past UNPACK_PATIENCE it
    # raises, and the removal stays running for a later try (the next
    # Waive or the hourly sweep).
    def wait_for_deploy_work(app_id, deploy_id)
      in_flight = -> { @store.unpacks(app_id).select { |unpack| unpack["deploy_id"] == deploy_id } }
      wait_until_ended(in_flight, "the worker of #{deploy_id} may still be making its files")
    end

    # Waits until no version of the deploy may still be published: its
    # publication's mark (Deployer::PUBLISHING) has gone or passed. A
    # publication that answered nothing keeps its mark until then. Past
    # UNPACK_PATIENCE it raises, as above.
    def wait_for_publication(deploy_id)
      in_flight = lambda do
        publishing = @store.deploy(deploy_id).to_h[Deployer::PUBLISHING]
        publishing ? [{ "until" => publishing }] : []
      end
      wait_until_ended(in_flight, "the worker of #{deploy_id} may still be publishing its version")
    end

    # The deploy's version as recorded, and any version described with the
    # deploy's ID whose publication answered nothing (Deployer#record_version),
    # unless it is the live one.
    def delete_versions!(app, deploy)
      name = Deployer.function_name(app["app_id"])
      versions = ([deploy["version"]] + @deps.functions.versions_described(name, deploy["deploy_id"])).compact.uniq
      (versions - [app["live_version"]]).each { |version| @deps.functions.delete_version(name, version) }
    end

    # Another deletion of the image holds its mark: it is not known to have
    # landed, so the removal stays running for a later try.
    def delete_image!(app, grant)
      return unless Images.delete_unused(@deps, app["app_id"], grant["image_digest"]) == :busy
      raise RemovalUnfinished, "another deletion of #{grant["image_digest"]} may still be under way"
    end

    # A Waive of the deploy that answers, when the app was live before it
    # (HA-11): the route and the app's live fields go back to the version
    # that was live before, in one transaction, only while the app is still
    # live on this deploy, so a later deploy's switch is never undone. That
    # version, its image and files are still there: a deploy's cleanup
    # deletes only what the version before it replaced (Deployer#clean_up!).
    # It goes back only as Deployer.restorable_previous allows: never one
    # found running another image, waived, or whose image is not its
    # approved digest. With none, the route is withdrawn instead, so the
    # waived deploy's version, which is deleted next, never answers.
    # Returns the app.
    def restore_previous!(app, deploy)
      previous = Deployer.restorable_previous(@deps, deploy)
      begin
        if previous
          @store.restore!(app, deploy, previous)
          @deps.log.call({ "event" => "deploy_restored", "deploy_id" => deploy["deploy_id"], "app_id" => app["app_id"] })
          return @store.app(app["app_id"])
        end
      rescue ConditionFailed
        app = @store.app(app["app_id"])
      end
      begin
        @store.withdraw_route!(app, deploy)
        @deps.log.call({ "event" => "deploy_route_withdrawn", "deploy_id" => deploy["deploy_id"], "app_id" => app["app_id"] })
      rescue ConditionFailed
        nil
      end
      # A version found running another image on its way back goes now
      # that no route names it.
      Deployer.retire_wrong_previous(@deps, deploy)
      @store.app(app["app_id"])
    end

    # Marks the live deploy's replaced version, the waived one, as being
    # deleted, only while the app is still live on that deploy as read
    # (Store#retire_previous!). When the app changed after the read, the
    # removal deletes nothing now and stays running for a later try.
    def retire_waived!(app, live)
      @store.retire_previous!(app["app_id"], live["deploy_id"])
    rescue ConditionFailed
      raise RemovalUnfinished, "the app changed while its removal read it"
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

  # The teardown worker's events (handlers.rb, teardown_worker): a
  # removal of an app or of one deploy, an account's teardown, and a
  # deploy the hourly sweep hands over (Jobs#sweep).
  module TeardownWorker
    module_function

    def run(deps, event)
      if event["remove_app"]
        Remover.new(deps).run(event["remove_app"])
      elsif event["remove_deploy"]
        Remover.new(deps).run_deploy_removal(event["remove_deploy"])
      elsif event["clean_up"]
        # A deploy the hourly sweep found with its cleanup unfinished, its
        # switched version unchecked or a repair pending: never its steps
        # or its receipt (Deployer#repair).
        Deployer.new(deps).repair(event["clean_up"])
      else
        Teardown.new(deps).run(event.fetch("teardown_account"))
      end
    end
  end
end
