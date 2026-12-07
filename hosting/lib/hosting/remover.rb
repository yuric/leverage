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
    # Called by the control API, the admin API and the hourly sweep, never
    # by the teardown worker, which has no name to invoke itself by and no
    # right to. as_read: the app as read when a Waive chose to remove the
    # whole app (remove_deploy); the mark is written only while the app
    # has still never been live and is otherwise as read
    # (Store#removal_mark), and Changed is raised otherwise, so a deploy
    # that went live, a grant issued or a login another grant's deploy
    # began making meanwhile keeps the app.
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
        condition = as_read ? @store.removal_mark(as_read) : { not_in: { "state" => %w[removed removing] } }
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

    # The removal of one grant's deploy: a Waive of a started deploy, or
    # the owner's Remove app for a deploy whose receipt was never
    # accepted, which the request does not tell apart (ADR 0035, item 5).
    #
    # {scope: "app"} when the whole app is this removal's alone
    # (whole_app?): no other grant has a part in it, and it has never
    # been live or has been live only through this grant's deploy. So a
    # first deploy that went live and failed afterwards, or whose
    # receipt the Mac refused, goes with its app, database and place.
    #
    # Otherwise only what the deploy published goes: {scope: "deploy",
    # done:, app:}, carried out by the teardown worker
    # (run_deploy_removal). On an app that a second grant's deploy has
    # been live on, that is every removal of one grant's deploy: the
    # function, the name, the place, the database and the login stay,
    # whoever made them, and go only with the removal of the app (HA-11,
    # HA-12). When the waived deploy is what answers, the worker first
    # puts the earlier version back (Store#restore!), or withdraws the
    # route when there is none to put back.
    #
    # The Waive revokes the deploy's grant first, and fails the deploy if
    # it has not ended: a worker still queued or running can then neither
    # switch (Store#switch! checks the grant) nor store a receipt.
    #
    # A live deploy that replaced a version which cannot be put back
    # (one that records the version but not its deploy, or whose replaced
    # version a later deploy's cleanup deleted, previous_retired) keeps
    # answering: nothing goes, and the answer is done. Only for a Waive
    # not yet begun, judged from the grant, the deploy and the app read
    # together as of one moment (Store#waive_snapshot): a Waive whose
    # grant is revoked or whose removal is recorded is carried on and
    # answered as recorded, though a Waive of the deploy it replaced has
    # retired that deploy since. A Waive that revoked its grant and
    # stopped before it recorded its removal is so started when asked
    # again.
    def remove_deploy(app, grant)
      # An app already being removed, by this removal's own last write
      # (finish_deploy_removal!) or another's: the answer is the app's.
      return { scope: "app" } if %w[removing removed].include?(app["state"]) || whole_app?(app, grant["grant_id"])
      deploy = nil
      # A grant read with no deploy is revoked only while it still has
      # none; one that took a deploy since is decided as one with a deploy.
      if !grant["deploy_id"] && !grant["revoked"]
        begin
          @store.revoke_grant(grant["grant_id"], without_deploy: true)
        rescue ConditionFailed
          grant = @store.grant(grant["grant_id"])
        end
      end
      if grant["deploy_id"]
        decided = decide_waive(app, grant)
        return decided if decided.is_a?(Hash)

        grant, deploy = decided
      end

      fail_unfinished!(deploy)
      start_deploy_removal(@store.grant(grant["grant_id"]))
      # Read in this order: the removal's last write may mark the app
      # removing with the grant's removal done, and then the removal is
      # not done until the app is removed.
      done = @store.grant(grant["grant_id"])["removal"] == "done"
      app = @store.app(app["app_id"])
      { scope: "deploy", done: done && app["state"] != "removing", app: app }
    end

    # A Waive's choice, from one snapshot of the grant, its deploy and the
    # app, and its revocation written only while all three still are as
    # that snapshot read them (Store#revoke_grant_as_read). Refused, the
    # choice is made again from a new snapshot, DECIDE_TRIES times in all,
    # and then Busy (503). So a Waive that paused after its choice never
    # revokes a deploy that another Waive, deciding from what changed
    # since, answered as kept. Returns the answer (a Hash) when nothing
    # is to be removed, else [grant, deploy] with the grant revoked.
    DECIDE_TRIES = 3

    def decide_waive(app, grant)
      DECIDE_TRIES.times do
        grant_now, deploy, app_now = @store.waive_snapshot(grant["grant_id"], grant["deploy_id"], app["app_id"])
        grant_now ||= grant
        # A whole-app removal begun since the first look: the answer is
        # the app's, before any shortcut.
        return { scope: "app" } if app_now.nil? || %w[removing removed].include?(app_now["state"])
        if keeps_answering?(grant_now, deploy, app_now)
          @deps.log.call({ "event" => "deploy_restore_unknown", "deploy_id" => deploy["deploy_id"] })
          return { scope: "deploy", done: true, app: app_now }
        end
        return [grant_now, deploy] if grant_now["revoked"]

        begin
          @store.revoke_grant_as_read(grant_now, deploy, app_now)
          return [grant_now.merge("revoked" => true), deploy]
        rescue ConditionFailed
          next
        end
      end
      raise Busy, "the app kept changing while the Waive decided"
    end

    # From one snapshot: a Waive not yet begun (its grant not revoked, no
    # removal recorded) of the deploy the live app answers with, whose
    # replaced version cannot be put back.
    def keeps_answering?(grant, deploy, app)
      return false unless grant && deploy && app && app["state"] == "live" && !grant["revoked"] && grant["removal"].nil?
      return false unless deploy["deploy_id"] == app["live_deploy_id"]
      replaced = deploy.values_at("previous_version", "previous_digest", "previous_site_prefix").any?
      replaced && (deploy["previous_deploy_id"].nil? || deploy["previous_retired"]) ? true : false
    end

    # Whether the removal of grant_id's deploy takes the whole app: no
    # other grant has a part in it (others_use?), and the app has never
    # been live, or has been live only through this grant's deploy or
    # one whose own Waive is done (Store.only_live_grant). The app and
    # what it holds are then this removal's alone.
    def whole_app?(app, grant_id)
      return false if others_use?(app, grant_id)
      return true unless Store.been_live?(app)
      only = Store.only_live_grant(app)
      !only.nil? && (only == grant_id || waived?(only))
    end

    # Whether a grant other than grant_id still has a part in an app that
    # has never been live: the app's newest grant, or one that owns,
    # claims or made something of it, unless its own Waive is done.
    def others_use?(app, grant_id)
      others = [app["latest_grant_id"]].compact - [grant_id] + @store.other_grants_with_resources(app, grant_id)
      others.uniq.any? { |other| !waived?(other) }
    end

    # A grant whose Waive has revoked it and finished its removal.
    def waived?(grant_id)
      grant = @store.grant(grant_id)
      !grant.nil? && grant["revoked"] == true && grant["removal"] == "done"
    end

    # After the revocation: a deploy that has not ended is failed.
    def fail_unfinished!(deploy)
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
      return unless app
      # A second delivery after this Waive's last write, which also
      # marked the app removing (finish_deploy_removal!): the removal of
      # the whole app is still owed, and is carried out here.
      return run(app["app_id"]) if grant["removal"] == "done" && app["state"] == "removing"
      return unless grant["removal"] == "running"
      deploy = grant["deploy_id"] && @store.deploy(grant["deploy_id"])
      if deploy
        wait_for_deploy_work(app["app_id"], deploy["deploy_id"])
        deploy = @store.deploy(deploy["deploy_id"])
        app = restore_previous!(app, deploy) if deploy["deploy_id"] == app["live_deploy_id"] && app["state"] == "live"
        # Neither the restore nor the withdrawal was written, and the
        # app still answers with the waived deploy: a refused write says
        # only that something was not as read, so nothing is recorded
        # done and the next run reads again.
        if deploy["deploy_id"] == app["live_deploy_id"] && app["state"] == "live"
          raise RemovalUnfinished, "the app still answers with the waived deploy #{deploy["deploy_id"]}"
        end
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
      run(app["app_id"]) if finish_deploy_removal!(grant)
    end

    # The Waive's last write (Store#finish_deploy_removal): its removal is
    # done and, when this was the last grant with a part in an app that
    # has never been live, the app is marked removing in the same
    # transaction. Returns whether it was: the caller then removes the
    # whole app itself (run), in this invocation, since the teardown
    # worker cannot invoke itself; when it stops first, a second delivery
    # (run_deploy_removal) or the hourly sweep (Jobs#sweep, removing apps)
    # finds the mark and does. Two Waives begun together each find the
    # other grant still there when they begin; the one whose removal ends
    # last makes the choice here.
    #
    # On a web app this is written only under the app's database lease
    # (DatabaseLease; ADR 0035), in the one transaction that checks the
    # lease is still this run's. The grant was revoked before the lease
    # was taken, and a deploy worker asks for its grant's revocation
    # under the lease before anything it makes (Deployer#step_database),
    # so once this run holds the lease and has raised the database's fence,
    # no worker of the waived deploy can make anything more: a paused one's
    # fenced statements meet the fence, and it sends no CREATE DATABASE
    # without the mark this run looks for (landed!). A second delivery of
    # the same removal, or a run whose lease ran out, finds the lease
    # another's and stays unfinished, for the next run.
    #
    # A database or login kept for a newer grant (settle_database!) is
    # kept only while that grant is still the app's newest and not
    # revoked, which the last write checks in its own transaction. Refused
    # for that, the Waive settles the database again under the same
    # lease, a few times, and then leaves its removal running.
    def finish_deploy_removal!(grant)
      grant_id = grant["grant_id"]
      app = @store.app(grant["app_id"])
      return finish(grant_id, app["app_id"]) unless app["stack"] == "web_app"
      wait_for_making(app["app_id"])
      DatabaseLease.hold(@deps, app["app_id"], "waive #{grant_id}") do |lease|
        landed!(lease)
        taken = KEPT_FOR_CHANGED
        SETTLE_TRIES.times do
          kept_for = settle_database!(lease, grant_id)
          taken = finish(grant_id, app["app_id"], holder: lease.holder, token: lease.token, kept_for: kept_for)
          break unless taken == KEPT_FOR_CHANGED
        end
        raise RemovalUnfinished, "the grant the database of #{app["app_id"]} was kept for kept changing" if taken == KEPT_FOR_CHANGED
        taken
      end
    rescue DatabaseLease::Held, DatabaseLease::Lost, AppDatabase::Fenced, ConditionFailed => e
      raise RemovalUnfinished, e.message
    end

    SETTLE_TRIES = 3
    # finish's answer when the grant a database was kept for is no longer
    # the app's newest, or is revoked: nothing is written, and the
    # database is settled again.
    KEPT_FOR_CHANGED = :kept_for_changed

    # Writes the removal done, with the whole app's mark when it is this
    # grant's to take; whether the app was marked. Every such write holds
    # only while no other removal's last write came since the app was
    # read (Store::REMOVALS_ENDED), on a static site too, which has no
    # lease: of two Waives that each read the other unfinished, the
    # second to write is refused, reads the first done, and takes the
    # app. A refused write is no finding about the app: it is read and
    # decided again, a few times, and then left for the next run.
    #
    # kept_for: the newer grant a database or login this Waive kept was
    # kept for. The write then holds only while that grant is still the
    # app's newest and not revoked; KEPT_FOR_CHANGED, with nothing
    # written, once it is not.
    def finish(grant_id, app_id, kept_for: nil, **lease)
      FINISH_TRIES.times do
        app = @store.app(app_id)
        return KEPT_FOR_CHANGED if kept_for && (app["latest_grant_id"] != kept_for || !newer_grant_wants_database?(app, grant_id))
        take = app["state"] == "reserved" && whole_app?(app, grant_id)
        begin
          @store.finish_deploy_removal(grant_id, app_id, **lease, as_read: app, take: take, kept_for: kept_for,
                                                                  now: Time3339.format(@deps.now))
          return take
        rescue ConditionFailed
          # The app is not as read: another removal's last write, a
          # switch, a grant, or a lease that is no longer this run's.
          # Whichever, the choice is made again from the app as it is.
          next
        end
      end
      raise RemovalUnfinished, "the app of #{grant_id} changed while its removal ended"
    end

    FINISH_TRIES = 3

    # Under the lease: what a stopped drop or an unpublished making left
    # goes in every case (sealed or condemned databases under names of
    # their own, never the app's). The app's database and login go only
    # on an app that has never been live, each only when this grant's
    # deploy worker made it (Store::DATABASE_MAKER, Store::LOGIN_MAKER,
    # recorded under the lease by the worker that found it not there),
    # or a grant's whose own Waive is done and had to keep it for a
    # newer grant, and only when no newer grant that is not waived asks for a database
    # (its deploy may have reused them already, or may yet). The login
    # goes only once no database is left.
    #
    # Before the first statement the Waive writes its mark
    # (Store::WAIVE_DROPPING), only while the app has still never been
    # live and its newest grant is the one just read; no switch commits
    # while the mark is there. So either the mark was first, and nothing
    # is live or goes live while this drops, or a switch was, and this
    # drops nothing. On an app that has been live nothing of the app is
    # dropped here: what a failed deploy made there and nobody uses stays
    # until the app is removed.
    #
    # Returns the newer grant the database and login were kept for
    # (in_use), which the last write checks is still the newest and not
    # revoked (finish); nil when nothing was kept for a grant.
    def settle_database!(lease, grant_id)
      app = lease.app
      app_id = app["app_id"]
      database = AppDatabase.new(@deps.database, log: @deps.log)
      database.drop_leftovers!(app_id, lease: lease)
      made = makers_to_settle(app, grant_id)
      return if made.empty?
      marked = false
      MARK_TRIES.times do
        # Read again before each try: a mark refused says only that the
        # app changed after it was read, not what uses the database.
        app = @store.app(app_id)
        made = makers_to_settle(app, grant_id)
        return if made.empty?
        reason = if Store.been_live?(app) then "has_been_live"
                 elsif newer_grant_wants_database?(app, grant_id) then "in_use"
                 end
        if reason
          @deps.log.call({ "event" => "waived_database_kept", "grant_id" => grant_id, "app_id" => app_id, "reason" => reason })
          return reason == "in_use" ? app["latest_grant_id"] : nil
        end
        break marked = true if lease.mark_dropping(grant_id, app["latest_grant_id"])
      end
      # The app kept changing: nothing is dropped and nothing is kept for
      # nobody. The removal stays running and decides again at its next run.
      raise RemovalUnfinished, "the app of #{grant_id} changed while its Waive settled the database" unless marked
      if made.key?(:database)
        database.drop_database!(app_id, lease: lease)
        lease.clear_maker(:database, app[made[:database]])
        @deps.log.call({ "event" => "waived_database_dropped", "grant_id" => grant_id, "app_id" => app_id, "resource" => "database" })
      end
      return unless made.key?(:login) && !database.database?(app_id)
      database.drop_login!(app_id, lease: lease)
      lease.clear_maker(:login, app[made[:login]])
      @deps.log.call({ "event" => "waived_database_dropped", "grant_id" => grant_id, "app_id" => app_id, "resource" => "login" })
      nil
    end

    MARK_TRIES = 3

    # The makers' records a Waive of grant_id settles: its own grant's,
    # and those of a grant whose Waive is done, which that Waive had to
    # keep for a newer grant since waived.
    def makers_to_settle(app, grant_id)
      Store::MAKERS.select { |_, attribute| app[attribute] && (app[attribute] == grant_id || waived?(app[attribute])) }
    end

    # Whether the app's newest grant is another one, not waived, whose
    # manifest asks for a database.
    def newer_grant_wants_database?(app, grant_id)
      latest = app["latest_grant_id"]
      return false if latest.nil? || latest == grant_id
      newer = @store.grant(latest)
      !newer.nil? && !newer["revoked"] && newer.dig("manifest", "database") == true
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
    #
    # Both write the name the app has (HA-28): one refused because a
    # rename landed after the app was read is made again on the app as it
    # now is, so the version goes back, or the route goes, under the new
    # name, never on the one the app left.
    def restore_previous!(app, deploy)
      previous = Deployer.restorable_previous(@deps, deploy)
      begin
        if previous
          app = on_current_name(app) { |current| @store.restore!(current, deploy, previous) }
          @deps.log.call({ "event" => "deploy_restored", "deploy_id" => deploy["deploy_id"], "app_id" => app["app_id"] })
          return @store.app(app["app_id"])
        end
      rescue ConditionFailed
        app = @store.app(app["app_id"])
      end
      begin
        on_current_name(app) { |current| @store.withdraw_route!(current, deploy) }
        @deps.log.call({ "event" => "deploy_route_withdrawn", "deploy_id" => deploy["deploy_id"], "app_id" => app["app_id"] })
      rescue ConditionFailed
        nil
      end
      # A version found running another image on its way back goes now
      # that no route names it.
      Deployer.retire_wrong_previous(@deps, deploy)
      @store.app(app["app_id"])
    end

    # Renames of one write before it is refused for good: one more for
    # each rename that lands while it runs.
    NAME_TRIES = 3

    # Yields the app, and again, read anew, while a refusal of the write
    # is a rename's: the app has another name now. Returns the app the
    # write was made on; ConditionFailed otherwise.
    def on_current_name(app)
      NAME_TRIES.times do |try|
        yield app
        return app
      rescue ConditionFailed
        current = @store.app(app["app_id"])
        raise if current.nil? || current["name"] == app["name"] || try == NAME_TRIES - 1
        app = current
      end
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
        # Every name the account's apps have now, never one an app has
        # left (Store#account_names, HA-28).
        @store.account_names(account_id).each_key do |name|
          @store.write_account_name(name, set: { "account_state" => "tearing_down" })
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
      elsif event["prune_images"]
        # An app whose repository the hourly figures found holding images
        # nothing may bring live (Images.prune).
        Images.prune(deps, event["prune_images"], event["digests"])
      else
        Teardown.new(deps).run(event.fetch("teardown_account"))
      end
    end
  end
end
