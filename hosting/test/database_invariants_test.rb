require_relative "test_helper"

# The second review of #299 (ADR 0035), one case for each invariant it
# found broken. A credential is judged as a fresh connection would judge
# it (Fakes::Database#opens?, which the fake app's migration and health
# check also ask), never from a field the hosting service keeps.
class DatabaseInvariantsTest < Minitest::Test
  NO_DATABASE = World::WEB_APP.merge("database" => false).freeze
  WRONG_DIGEST = ("0badc0de" * 8).freeze
  # A worker that Lambda stopped: not a StandardError, so nothing the
  # worker rescues.
  Died = Class.new(Exception) # rubocop:disable Lint/InheritException

  def setup
    @w = World.new
    @w.metrics.database_state = :awake
  end

  def login(app_id)
    Hosting::AppDatabase.login(app_id)
  end

  def started_deploy(digest, manifest: World::WEB_APP)
    _, grant = @w.grant(digest: digest, manifest: manifest)
    @w.registry.push(grant["app"]["app_id"], digest)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    [grant, started]
  end

  def run_deploy(deploy_id)
    Hosting::Deployer.new(@w.deps).run(deploy_id)
  end

  def waive(grant_id)
    @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
            { "action_id" => World::ACTION, "grant_id" => grant_id })
  end

  # The teardown worker's queued jobs; a removal left unfinished is what
  # Lambda's retry and the hourly sweep run again.
  def run_teardown
    @w.run_teardown_worker
  rescue Hosting::RemovalUnfinished
    nil
  end

  def app_key(app_id)
    { "pk" => "APP##{app_id}", "sk" => "APP" }
  end

  def function(app_id)
    @w.functions.functions.fetch(Hosting::Deployer.function_name(app_id))
  end

  # Whether the app's live version opens its database now.
  def live_version_connects?(app_id)
    app = @w.store.app(app_id)
    url = function(app_id).dig(:versions, app["live_version"], :environment, "DATABASE_URL")
    !url.nil? && @w.database.opens?(url)
  end

  # The versions named fail their health check whatever their database
  # says; every other answers as the fake app does.
  def failing_versions(app_id, failing)
    name = Hosting::Deployer.function_name(app_id)
    functions = @w.functions
    functions.handlers[name] = lambda do |payload, qualifier, _timeout|
      if failing.include?(qualifier) && payload != Hosting::AppEvents::MIGRATE
        next JSON.generate({ "statusCode" => 500, "headers" => {}, "body" => "" })
      end
      functions.healthy_app(payload, qualifier, name)
    end
  end

  # The worker dies at the first statement matching pattern: before it is
  # sent (:before; the statement is returned, to land later) or just
  # after it ran (:after).
  def die_at(pattern, moment)
    database = @w.database
    original = database.method(:execute)
    held = []
    database.define_singleton_method(:execute) do |sql|
      matches = held.empty? && Fakes::Database.inner(sql).match?(pattern)
      if matches && moment == :before
        held << sql
        raise Died, "made-up worker timeout"
      end
      result = original.call(sql)
      if matches
        held << sql
        raise Died, "made-up worker timeout"
      end
      result
    end
    begin
      yield
      flunk "no statement matched #{pattern.inspect}"
    rescue Died
      held.first
    ensure
      database.define_singleton_method(:execute, original)
    end
  end

  def leftovers
    @w.database.databases.keys.grep(/\A(making|dropping)_/)
  end

  # --- Finding 3: a staging database -----------------------------------------

  # A live app's login is there; a deploy that adds a database dies just
  # after its CREATE DATABASE. What it left is the administrator's, never
  # the login's (which a live version of the app may hold, and whose
  # owner's rights would let it open the database), and allows no
  # connection; and the minute guard drops it, with no later deploy.
  def test_a_staging_database_is_the_administrators_and_the_guard_reaps_it
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    _, a = started_deploy(World::OTHER_DIGEST)
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    assert_includes @w.database.roles.keys, login(app_id)
    _, started = started_deploy(World::THIRD_DIGEST)
    die_at(/\ACREATE DATABASE/, :after) { run_deploy(started["deploy_id"]) }
    staging = leftovers
    assert_equal 1, staging.length
    refute_equal login(app_id), @w.database.databases[staging.first], "the login does not own the staging database"
    refute @w.database.connectable?(staging.first)

    @w.time += 200 # the dead worker's lease has passed
    Hosting::Jobs.new(@w.deps).database_guard
    assert_empty leftovers, "the guard dropped it"
  end

  # A deploy's worker dies with its CREATE DATABASE sent and not yet run.
  # A Waive of its grant is not done while that statement may still land;
  # once it cannot, the removal drops what landed and is done.
  def test_a_waive_is_not_done_while_its_deploys_create_database_may_still_land
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    grant, started = started_deploy(World::OTHER_DIGEST)
    create = die_at(/\ACREATE DATABASE/, :before) { run_deploy(started["deploy_id"]) }
    waive(grant["grant_id"])
    run_teardown
    refute_equal "done", @w.store.grant(grant["grant_id"])["removal"], "the CREATE DATABASE may still land"
    @w.database.execute(create)
    refute_empty leftovers

    @w.time += 1100
    Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => grant["grant_id"] })
    assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    assert_empty leftovers
    refute_includes @w.database.databases.keys, login(app_id)
  end

  # --- Finding 4: the password a version that may serve holds ---------------

  # The app is live on version 1 and its database. A redeploy switches,
  # is found running another image and has its route withdrawn; putting
  # version 1 back meets a conflict, so the repair is pending and the app
  # names no live version. A deploy of a new grant runs meanwhile and
  # fails its health check. Version 1, put back by the sweep, still opens
  # the database.
  def test_a_deploy_during_a_pending_restore_keeps_the_password_of_the_version_to_put_back
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, started = started_deploy(World::OTHER_DIGEST)
    signer = @w.signer
    sign = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise Died, "made-up worker timeout" }
    assert_raises(Died) { run_deploy(started["deploy_id"]) }
    signer.define_singleton_method(:sign, sign)
    function(app_id)[:versions].fetch("2")[:image_uri] = "#{@w.registry.repository_uri(app_id)}@sha256:#{WRONG_DIGEST}"
    store = @w.store
    restore = store.method(:restore!)
    store.define_singleton_method(:restore!) { |*, **| raise Hosting::Busy, "made-up transaction conflict" }
    run_deploy(started["deploy_id"])
    store.define_singleton_method(:restore!, restore)
    assert_equal %w[reserved pending], [@w.store.app(app_id)["state"], @w.store.deploy(started["deploy_id"])["repair"]]

    failing_versions(app_id, ["3"])
    assert_equal "health_check_failed", @w.deploy!(digest: World::THIRD_DIGEST).dig("failure", "code")

    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    assert_equal %w[live 1], @w.store.app(app_id).values_at("state", "live_version")
    assert live_version_connects?(app_id), "version 1 opens its database"
  end

  # The first deploy of an app publishes its version and its worker ends
  # in the health check with an exception that unwinds it, so its hold
  # of the deploy is released (a worker Lambda ends at its timeout is
  # the next test). The worker's second delivery reuses the version
  # already published, so it must keep that version's password: the
  # deploy succeeds and its version opens the database.
  def test_a_redelivered_deploy_keeps_the_password_of_the_version_it_published
    grant, started = started_deploy(World::DIGEST)
    app_id = grant["app"]["app_id"]
    name = Hosting::Deployer.function_name(app_id)
    functions = @w.functions
    functions.handlers[name] = lambda do |payload, qualifier, _timeout|
      raise Died, "made-up worker timeout" unless payload == Hosting::AppEvents::MIGRATE
      functions.healthy_app(payload, qualifier, name)
    end
    assert_raises(Died) { run_deploy(started["deploy_id"]) }
    assert_equal "1", @w.store.deploy(started["deploy_id"])["version"]
    functions.handlers.delete(name)

    @w.time += 30
    assert_equal "succeeded", run_deploy(started["deploy_id"])["state"]
    assert live_version_connects?(app_id)
  end

  # Third review, finding 6: the same, with the worker ended as Lambda
  # ends one at its timeout, which runs no cleanup: its hold of the
  # deploy (900 seconds) and its published version stay. A delivery while
  # the hold lasts stops as a duplicate and sends the cluster nothing;
  # one after it finds the deploy past its deadline and fails it before
  # any step. Neither changes the login's password. A deploy of a new
  # grant then keeps nothing of the dead one's and goes live.
  def test_a_deploy_killed_after_publishing_is_never_run_again_and_changes_no_password
    grant, started = started_deploy(World::DIGEST)
    app_id = grant["app"]["app_id"]
    name = Hosting::Deployer.function_name(app_id)
    deploy_key = { "pk" => "DEPLOY##{started["deploy_id"]}", "sk" => "DEPLOY" }
    functions = @w.functions
    kv = @w.kv
    left = nil
    functions.handlers[name] = lambda do |payload, qualifier, _timeout|
      next functions.healthy_app(payload, qualifier, name) if payload == Hosting::AppEvents::MIGRATE
      left = kv.get(:records, deploy_key)
      raise Died, "made-up hard timeout"
    end
    assert_raises(Died) { run_deploy(started["deploy_id"]) }
    functions.handlers.delete(name)
    kv.put(:records, left) # Lambda ended the process: nothing was released.
    held = @w.store.deploy(started["deploy_id"])
    assert_equal ["1", "running"], held.values_at("version", "state")
    assert_equal @w.time + Hosting::Deployer::WORKER_SECONDS, Time.iso8601(held["worker_until"]), "the hold is still there"
    verifier = @w.database.roles[login(app_id)][:verifier]

    sent = @w.database.sent.length
    @w.time += 30
    assert_equal "running", run_deploy(started["deploy_id"])["state"], "a duplicate while the hold lasts"
    @w.time += Hosting::Deployer::WORKER_SECONDS
    stored = run_deploy(started["deploy_id"])
    assert_equal %w[failed internal], [stored["state"], stored.dig("failure", "code")], "past its deadline"
    assert_equal sent, @w.database.sent.length, "no redelivery sent the cluster a statement"
    assert_equal verifier, @w.database.roles[login(app_id)][:verifier]
    assert_equal "reserved", @w.store.app(app_id)["state"]

    assert_equal "succeeded", @w.deploy!(digest: World::OTHER_DIGEST)["state"]
    assert live_version_connects?(app_id)
  end

  # --- Finding 5: the size cap -----------------------------------------------

  def oversized!(app_id, over: true)
    @w.database.sizes[login(app_id)] = over ? Hosting::AppDatabase::SIZE_LIMIT + 1 : 1
  end

  # The figures open a database that is under the cap again, and the
  # record of that is never written. The database grows over the cap
  # again: the minute guard closes it, whatever the record says.
  def test_the_guard_closes_a_database_whose_opening_was_never_recorded
    app_id = @w.deploy!["app"]["app_id"]
    oversized!(app_id)
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 0, @w.database.roles[login(app_id)][:limit]
    oversized!(app_id, over: false)
    kv = @w.kv
    update = kv.method(:update)
    kv.define_singleton_method(:update) do |table, key, **options|
      raise "made-up write failure" if options[:set]&.key?("database_full")
      update.call(table, key, **options)
    end
    Hosting::Jobs.new(@w.deps).figures
    kv.define_singleton_method(:update, update)
    assert_equal Hosting::AppDatabase::CONNECTION_LIMIT, @w.database.roles[login(app_id)][:limit], "opened"

    oversized!(app_id)
    @w.time += 200
    Hosting::Jobs.new(@w.deps).database_guard
    assert_equal 0, @w.database.roles[login(app_id)][:limit], "closed again"
    refute live_version_connects?(app_id)
  end

  # A Waive drops a database that was closed at the cap. The next deploy
  # makes an empty one, which accepts its first migration.
  def test_a_database_made_after_a_full_one_was_dropped_is_open
    first = @w.deploy!(manifest: NO_DATABASE)
    app_id = first["app"]["app_id"]
    failing_versions(app_id, ["2"])
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    oversized!(app_id)
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 0, @w.database.roles[login(app_id)][:limit]
    waive(failed["grant_id"])
    @w.run_teardown_worker
    refute_includes @w.database.databases.keys, login(app_id)

    assert_equal "succeeded", @w.deploy!(digest: World::THIRD_DIGEST)["state"]
    assert live_version_connects?(app_id)
    assert_equal false, @w.store.app(app_id)["database_full"]
  end

  # --- Finding 6: a Waive on a reserved app ----------------------------------

  # A new app, never live. Grant A's deploy made only the login; grant
  # B's made the database and failed its health check. A Waive of B takes
  # the database B made, which nothing uses, keeps the login A made and
  # the app, and is done.
  def test_a_waive_on_a_reserved_app_takes_its_grants_database_and_keeps_anothers_login
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    @w.time += 1100
    failing_versions(app_id, ["1"])
    b = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", b.dig("failure", "code")
    assert_includes @w.database.databases.keys, login(app_id)

    _, body = waive(b["grant_id"])
    assert_equal "deploy", body.dig("removal", "scope")
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(b["grant_id"])["removal"]
    refute_includes @w.database.databases.keys, login(app_id), "the database B made goes"
    assert_includes @w.database.roles.keys, login(app_id), "the login A made stays"
    assert_equal "reserved", @w.store.app(app_id)["state"]
  end

  # --- The third review ------------------------------------------------------

  # Finding 1. A new app, never live. Grant A's deploy made the function,
  # the login and the database and failed its health check. Grant B's
  # deploy reuses them and has migrated; before it switches, A is waived.
  # B is still to use the database, so the Waive takes A's deploy only:
  # B goes live on the database it migrated.
  def test_a_waive_between_a_newer_deploys_migration_and_its_switch_keeps_the_database
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, ["1"])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    _, b = started_deploy(World::OTHER_DIGEST)
    name = Hosting::Deployer.function_name(app_id)
    functions = @w.functions
    waived = nil
    functions.handlers[name] = lambda do |payload, qualifier, _timeout|
      if payload != Hosting::AppEvents::MIGRATE && waived.nil?
        _, waived = waive(a_grant["grant_id"])
        run_teardown
      end
      functions.healthy_app(payload, qualifier, name)
    end
    assert_equal "succeeded", run_deploy(b["deploy_id"])["state"]
    assert_equal "deploy", waived.dig("removal", "scope")
    assert_equal "live", @w.store.app(app_id)["state"]
    assert live_version_connects?(app_id), "B's version opens the database it migrated"
  end

  # Finding 4, on an app that never went live. Grant A's deploy made only
  # the login; grant B's made the database and failed its health check.
  # A is waived while B may still use the login, then B: every grant of
  # the app is waived, so nothing of it stays.
  def test_two_waives_on_a_reserved_app_leave_no_login
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    @w.time += 1100
    failing_versions(app_id, ["1"])
    b = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", b.dig("failure", "code")

    _, body = waive(a_grant["grant_id"])
    assert_equal "deploy", body.dig("removal", "scope")
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(a_grant["grant_id"])["removal"]
    assert_includes @w.database.roles.keys, login(app_id), "B may still use the login"
    waive(b["grant_id"])
    @w.run_teardown_worker
    refute_includes @w.database.databases.keys, login(app_id)
    refute_includes @w.database.roles.keys, login(app_id), "the login A made goes with its last consumer"
  end

  # Finding 4, on a live app without a database. A redeploy of grant A
  # made only the login; one of grant B made the database and failed its
  # health check. A is waived, then B: B's Waive drops its database and
  # the login the earlier Waive had to keep. The app stays live.
  def test_two_waives_on_a_live_app_leave_no_login
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    a_grant, a = started_deploy(World::OTHER_DIGEST)
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    @w.time += 1100
    failing_versions(app_id, ["2"])
    b = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "health_check_failed", b.dig("failure", "code")

    waive(a_grant["grant_id"])
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(a_grant["grant_id"])["removal"]
    assert_includes @w.database.roles.keys, login(app_id), "B may still use the login"
    waive(b["grant_id"])
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(b["grant_id"])["removal"]
    refute_includes @w.database.databases.keys, login(app_id)
    refute_includes @w.database.roles.keys, login(app_id), "the login A made goes with its last consumer"
    assert_equal %w[live 1], @w.store.app(app_id).values_at("state", "live_version")
  end

  # Finding 3. The figures open a database under the cap again and the
  # record of that is never written, so it still says closed. The app
  # connects, and the database grows over the cap again. The guard sets
  # the connection limit to 0 and stops before it ends the sessions. Its
  # next pass finds the limit 0 and the record saying closed, and must
  # still end the session that goes on writing.
  def test_a_close_that_stopped_before_ending_the_sessions_is_finished_by_the_next_pass
    app_id = @w.deploy!["app"]["app_id"]
    oversized!(app_id)
    Hosting::Jobs.new(@w.deps).figures
    oversized!(app_id, over: false)
    kv = @w.kv
    update = kv.method(:update)
    kv.define_singleton_method(:update) do |table, key, **options|
      raise "made-up write failure" if options[:set]&.key?("database_full")
      update.call(table, key, **options)
    end
    Hosting::Jobs.new(@w.deps).figures
    kv.define_singleton_method(:update, update)
    assert_equal true, @w.store.app(app_id)["database_full"], "the opening was never recorded"
    @w.database.session!(login(app_id))

    oversized!(app_id)
    @w.time += 200
    @w.database.fail_on = "pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = "
    Hosting::Jobs.new(@w.deps).database_guard
    @w.database.fail_on = nil
    assert_equal [0, 1], [@w.database.roles[login(app_id)][:limit], @w.database.open_sessions[login(app_id)]]

    @w.time += 200
    Hosting::Jobs.new(@w.deps).database_guard
    assert_equal 0, @w.database.open_sessions[login(app_id)], "the session that was writing is ended"
    @w.database.session!(login(app_id)) rescue nil # rubocop:disable Style/RescueModifier
    assert_equal 0, @w.database.open_sessions[login(app_id)]
  end

  # Lambda cannot read a version's environment for a while (the
  # adapter's EnvironmentUnreadable).
  def unreadable_environments
    functions = @w.functions
    environment = functions.method(:environment)
    functions.define_singleton_method(:environment) { |*, **| raise Hosting::EnvironmentUnreadable, "made-up decrypt failure" }
    yield
  ensure
    functions.define_singleton_method(:environment, environment)
  end

  # Finding 2. The app is live on version 1 and its database. A redeploy
  # runs while Lambda cannot read version 1's environment: it must not
  # take that for a version without a credential and give the login a
  # new password. It fails before it changes the login.
  def test_a_redeploy_that_cannot_read_the_live_versions_environment_changes_no_password
    app_id = @w.deploy!["app"]["app_id"]
    verifier = @w.database.roles[login(app_id)][:verifier]
    failed = unreadable_environments { @w.deploy!(digest: World::OTHER_DIGEST) }
    assert_equal "database_failed", failed.dig("failure", "code")
    assert_equal verifier, @w.database.roles[login(app_id)][:verifier]
    assert live_version_connects?(app_id)
  end

  # Finding 2, a Waive: a database whose consumers cannot be read is not
  # unused. The removal stays running and drops it only once it can
  # read that nothing uses it.
  def test_a_waive_that_cannot_read_a_versions_environment_drops_nothing
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    failing_versions(app_id, ["2"])
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    waive(failed["grant_id"])
    unreadable_environments { run_teardown }
    assert_equal "running", @w.store.grant(failed["grant_id"])["removal"]
    assert_includes @w.database.databases.keys, login(app_id)
    @w.time += 1000
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
    refute_includes @w.database.databases.keys, login(app_id)
  end

  # --- The store's format (findings 1, 2 and 7) ------------------------------

  # The first deploy of the hosting service is ADR 0035's code or later.
  # An app record of any other format (none, or a newer one) is refused:
  # no database operation begins on it, and a removal drops nothing.
  def test_an_app_of_another_format_is_refused
    [nil, Hosting::Store::FORMAT + 1].each do |format|
      setup
      app_id = @w.deploy!["app"]["app_id"]
      grant_id = @w.store.app(app_id)["latest_grant_id"]
      @w.kv.update(:records, app_key(app_id), set: { "format" => format }.compact, remove: format ? [] : ["format"])
      sent = @w.database.sent.length
      assert_raises(Hosting::UnsupportedFormat) { @w.store.app(app_id) }
      assert_raises(Hosting::UnsupportedFormat) do
        Hosting::DatabaseLease.hold(@w.deps, app_id, "test", patience: 0) { flunk "the lease was taken" }
      end
      assert_raises(Hosting::UnsupportedFormat) { Hosting::TeardownWorker.run(@w.deps, { "remove_app" => app_id }) }
      assert_raises(Hosting::UnsupportedFormat) { Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => grant_id }) }
      assert_equal sent, @w.database.sent.length, "nothing reached the cluster"
      assert_includes @w.database.databases.keys, login(app_id)
      assert @w.functions.function_exists?(Hosting::Deployer.function_name(app_id))
    end
  end
  # Third review, finding 5: the scheduled jobs read every app at once.
  # After a rollback, an app a newer release made (another format) is one
  # of them: the jobs neither invoke it nor write to it, the account's
  # apps are refused as the app itself is, and the web app places are not
  # recounted over it, so the figures fail and admission stays closed.
  def test_the_scheduled_jobs_leave_an_app_of_another_format_alone
    app_id = @w.deploy!["app"]["app_id"]
    @w.kv.update(:records, app_key(app_id), set: { "format" => Hosting::Store::FORMAT + 1 })
    row = @w.kv.get(:records, app_key(app_id))
    jobs = Hosting::Jobs.new(@w.deps)
    @w.functions.async.clear
    @w.time += 3600
    oversized!(app_id)

    assert_equal 0, jobs.warm
    assert_empty @w.functions.async
    assert_raises(RuntimeError) { jobs.figures }
    jobs.database_guard
    jobs.sweep
    assert_equal row, @w.kv.get(:records, app_key(app_id)), "nothing was written to the app"
    assert_equal Hosting::AppDatabase::CONNECTION_LIMIT, @w.database.roles[login(app_id)][:limit]
    assert_empty @w.functions.async
    assert_raises(Hosting::UnsupportedFormat) { @w.store.apps_for_account(World::ACCOUNT) }
    assert_includes @w.lines, { "event" => "app_format_unsupported", "app_id" => app_id }

    @w.kv.update(:records, app_key(app_id), set: { "state" => "removing", "removal_started_at" => "2026-01-01T00:00:00Z" })
    jobs.sweep
    assert_empty @w.functions.async, "its removal is not started again"
  end
end
