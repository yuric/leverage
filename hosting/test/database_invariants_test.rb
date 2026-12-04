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

  # On an app that has never been live, a Waive drops a database that
  # was closed at the cap. The next deploy makes an empty one, which
  # accepts its first migration.
  def test_a_database_made_after_a_full_one_was_dropped_is_open
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    @w.time += 1100
    failing_versions(app_id, ["1"])
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    oversized!(app_id)
    @w.time += 200
    Hosting::Jobs.new(@w.deps).database_guard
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
  # health check. A is waived, then B. The app has been live: both
  # removals are done and neither drops the login or the database, which
  # stay until the app is removed (ADR 0035, item 5).
  def test_two_waives_on_a_live_app_drop_nothing_of_the_app
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    a_grant, a = started_deploy(World::OTHER_DIGEST)
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    @w.time += 1100
    failing_versions(app_id, ["2"])
    b = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "health_check_failed", b.dig("failure", "code")

    [a_grant, b].each do |grant|
      assert_equal "deploy", waive(grant["grant_id"]).last.dig("removal", "scope")
      @w.run_teardown_worker
      assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    end
    assert_includes @w.database.databases.keys, login(app_id)
    assert_includes @w.database.roles.keys, login(app_id)
    refute(@w.database.statements.any? { |statement| statement.start_with?("DROP") })
    assert_equal %w[live 1], @w.store.app(app_id).values_at("state", "live_version")

    @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove", { "action_id" => World::ACTION })
    @w.run_teardown_worker
    assert_empty @w.database.databases, "the removal of the app takes them"
    assert_empty @w.database.roles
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

  # --- The fourth review ------------------------------------------------------

  # Finding 1. Grant A's deploy makes the database and fails its health
  # check. Grant B's deploy reuses it, goes live and stores data; A is
  # waived, which keeps the database B uses. Two later deploys without a
  # database succeed, and their cleanup retires B's version, so no
  # version that may serve holds a DATABASE_URL any more. A failed deploy
  # that never asked for a database is then waived. The data B stored is
  # the app's (HA-12): no Waive drops it, and a later deploy with a
  # database reads it.
  def test_a_database_a_live_deploy_used_survives_every_later_waive
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, %w[1 5])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    assert_equal "succeeded", @w.deploy!(digest: World::OTHER_DIGEST)["state"]
    @w.database.rows[login(app_id)] << "what B's version stored"
    waive(a_grant["grant_id"])
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(a_grant["grant_id"])["removal"]

    2.times do |n|
      @w.time += 3600
      assert_equal "succeeded", @w.deploy!(digest: [World::THIRD_DIGEST, World::DIGEST][n], manifest: NO_DATABASE)["state"]
      @w.time += 3600
      Hosting::Jobs.new(@w.deps).sweep
      @w.run_teardown_worker
    end
    app = @w.store.app(app_id)
    assert_empty Hosting::DatabaseUse.urls(@w.deps, app), "no version that may serve holds a DATABASE_URL"

    @w.time += 3600
    failed = @w.deploy!(digest: World::OTHER_DIGEST, manifest: NO_DATABASE)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    waive(failed["grant_id"])
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
    assert_equal ["what B's version stored"], @w.database.rows[login(app_id)], "B's data is still there"

    @w.time += 3600
    assert_equal "succeeded", @w.deploy!(digest: World::THIRD_DIGEST)["state"]
    assert live_version_connects?(app_id)
    assert_equal ["what B's version stored"], @w.database.rows[login(app_id)], "a later deploy with a database reads it"
  end

  # A sibling of finding 1, and the fifth review's finding 2. Grant A's
  # deploy makes everything, fails and is waived. Grant B's deploy goes
  # live on it, stores data, is found running another image and has its
  # route withdrawn, with no earlier version to put back: the app is
  # reserved again, and B is not waived. A newer deploy then fails and
  # is waived; then grant C's deploy switches, which removes the record
  # of the withdrawal, fails for its receipt and is waived. The app has
  # been live since B's switch: no Waive takes the app or the database.
  def test_a_waive_never_takes_an_app_that_has_been_live
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, %w[1 3])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    _, b = started_deploy(World::OTHER_DIGEST)
    waive(a_grant["grant_id"])
    run_teardown
    signer = @w.signer
    sign = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise Died, "made-up worker timeout" }
    assert_raises(Died) { run_deploy(b["deploy_id"]) }
    signer.define_singleton_method(:sign, sign)
    assert_equal "live", @w.store.app(app_id)["state"]
    @w.database.rows[login(app_id)] << "what B's version stored"
    function(app_id)[:versions].fetch("2")[:image_uri] = "#{@w.registry.repository_uri(app_id)}@sha256:#{WRONG_DIGEST}"
    run_deploy(b["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal ["reserved", b["deploy_id"], true], app.values_at("state", Hosting::Store::WITHDRAWN_BY, Hosting::Store::LIVE_BEFORE)

    @w.time += 1100
    failed = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    assert_equal "deploy", waive(failed["grant_id"]).last.dig("removal", "scope")
    3.times { @w.run_teardown_worker }
    assert_equal "reserved", @w.store.app(app_id)["state"]

    @w.time += 1100
    signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    c = @w.deploy!(digest: World::DIGEST)
    signer.define_singleton_method(:sign, sign)
    assert_equal ["failed", true], [c["state"], @w.store.deploy(c["deploy_id"])["switched"]], "C switched, then failed"
    assert_nil @w.store.app(app_id)[Hosting::Store::WITHDRAWN_BY], "the switch removed the record of B's withdrawal"
    assert_equal "deploy", waive(c["grant_id"]).last.dig("removal", "scope")
    3.times { @w.run_teardown_worker }
    assert_equal "done", @w.store.grant(c["grant_id"])["removal"]
    app = @w.store.app(app_id)
    assert_equal ["reserved", true], app.values_at("state", Hosting::Store::LIVE_BEFORE)
    assert @w.functions.function_exists?(Hosting::Deployer.function_name(app_id))
    assert_equal ["what B's version stored"], @w.database.rows[login(app_id)]
    refute(@w.database.statements.any? { |statement| statement.start_with?("DROP DATABASE IF EXISTS #{login(app_id)}") })
  end

  # Fourth review, finding 4. A new app, never live, with two failed
  # deploys. Both are waived before either removal has run, so each
  # Waive finds the other grant still there and takes its deploy only.
  # When the last of the two removals ends, no grant has a part in the
  # app any more: the whole app goes, its function, database and place.
  def test_two_overlapping_waives_on_a_reserved_app_take_the_whole_app
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, %w[1 2])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    b = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", b.dig("failure", "code")
    places = @w.store.web_app_places_taken

    assert_equal "deploy", waive(a_grant["grant_id"]).last.dig("removal", "scope")
    assert_equal "deploy", waive(b["grant_id"]).last.dig("removal", "scope")
    3.times { @w.run_teardown_worker }
    assert_equal %w[done done], [a_grant, b].map { |grant| @w.store.grant(grant["grant_id"])["removal"] }
    assert_equal "removed", @w.store.app(app_id)["state"]
    refute @w.functions.function_exists?(Hosting::Deployer.function_name(app_id))
    assert_empty @w.database.databases
    assert_empty @w.database.roles
    assert_equal places - 1, @w.store.web_app_places_taken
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

  # --- The fifth review: an app that has been live (ADR 0035, item 5) --------

  # The removal of a Waive in a fiber of its own, paused before its first
  # statement to the cluster that matches pattern: it holds the lease
  # and has read the app.
  def paused_removal(grant_id, pattern = //)
    database = @w.database
    execute = database.method(:execute)
    deps = @w.deps
    fiber = Fiber.new do
      Hosting::TeardownWorker.run(deps, { "remove_deploy" => grant_id })
      :finished
    end
    paused = false
    database.define_singleton_method(:execute) do |sql|
      if !paused && Fiber.current == fiber && Fakes::Database.inner(sql).match?(pattern)
        paused = true
        Fiber.yield(:paused)
      end
      execute.call(sql)
    end
    assert_equal :paused, fiber.resume
    fiber
  end

  # The same, paused right before the write of its mark
  # (Store::WAIVE_DROPPING): everything it decides from is read.
  def removal_paused_before_its_mark(grant_id)
    kv = @w.kv
    update = kv.method(:update)
    deps = @w.deps
    fiber = Fiber.new do
      Hosting::TeardownWorker.run(deps, { "remove_deploy" => grant_id })
      :finished
    end
    paused = false
    kv.define_singleton_method(:update) do |table, key, **options|
      if !paused && Fiber.current == fiber && options[:set]&.key?(Hosting::Store::WAIVE_DROPPING)
        paused = true
        Fiber.yield(:paused)
      end
      update.call(table, key, **options)
    end
    assert_equal :paused, fiber.resume
    fiber
  end

  # Finding 1. The app is live on a version with no database. Grant A's
  # deploy makes the database and fails. Grant B's deploy has migrated.
  # A's Waive takes the lease and reads the app; only then B switches,
  # its version stores a row, its receipt fails and B's grant is revoked.
  # The Waive goes on from what it read: it drops nothing, since the app
  # has been live, and the row is still there.
  def test_a_waive_drops_nothing_a_deploy_went_live_on_while_it_held_the_lease
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    failing_versions(app_id, ["2"])
    a = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", a.dig("failure", "code")
    @w.time += 1100
    b_grant, b = started_deploy(World::THIRD_DIGEST)
    name = Hosting::Deployer.function_name(app_id)
    functions = @w.functions
    migrated = false
    functions.handlers[name] = lambda do |payload, qualifier, _timeout|
      if payload != Hosting::AppEvents::MIGRATE && !migrated
        migrated = true
        Fiber.yield(:migrated)
      end
      functions.healthy_app(payload, qualifier, name)
    end
    @w.signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    deploy = Fiber.new { run_deploy(b["deploy_id"]) }
    assert_equal :migrated, deploy.resume

    waive(a["grant_id"])
    @w.functions.async.clear
    removal = paused_removal(a["grant_id"])
    stored = deploy.resume
    assert_equal ["failed", true], stored.values_at("state", "switched"), "B switched, and its receipt failed"
    assert_equal b["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
    @w.database.rows[login(app_id)] << "what B's version stored"
    waive(b_grant["grant_id"])
    assert_equal true, @w.store.grant(b_grant["grant_id"])["revoked"]

    assert_equal :finished, removal.resume
    assert_equal "done", @w.store.grant(a["grant_id"])["removal"]
    assert_equal ["what B's version stored"], @w.database.rows[login(app_id)]
    run_teardown
    assert_equal "done", @w.store.grant(b_grant["grant_id"])["removal"]
    assert_equal ["what B's version stored"], @w.database.rows[login(app_id)], "B's own Waive drops nothing either"
    refute(@w.database.statements.any? { |statement| statement.start_with?("DROP") })
  end

  # An app that has never been live, where grant A's deploy made the
  # login and grant B's the database, and B is waived (its removal is
  # not yet run). Returns the app's ID and B's grant ID.
  def reserved_app_with_a_waived_database
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    @w.time += 1100
    failing_versions(app_id, ["1"])
    b = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", b.dig("failure", "code")
    failing_versions(app_id, [])
    assert_equal "deploy", waive(b["grant_id"]).last.dig("removal", "scope")
    @w.functions.async.clear
    [app_id, b["grant_id"]]
  end

  # The two directions of the Waive's mark and the switch. The Waive's
  # mark first: while the Waive drops the database its grant made, a
  # deploy that does not use the database cannot switch, and fails for a
  # reason to deploy again. Nothing is live while the drop runs.
  def test_no_deploy_switches_while_a_waive_drops_what_its_grant_made
    app_id, waived = reserved_app_with_a_waived_database
    removal = paused_removal(waived, /\AALTER DATABASE #{login(app_id)} RENAME/)
    assert_equal waived, @w.store.app(app_id)[Hosting::Store::WAIVE_DROPPING], "the mark is written before the first statement of the drop"

    failed = @w.deploy!(digest: World::THIRD_DIGEST, manifest: NO_DATABASE)
    assert_equal %w[failed internal], [failed["state"], failed.dig("failure", "code")]
    assert_match(/deploy again/, failed.dig("failure", "message"))
    assert_equal ["reserved", nil], @w.store.app(app_id).values_at("state", Hosting::Store::LIVE_BEFORE)

    assert_equal :finished, removal.resume
    refute_includes @w.database.databases.keys, login(app_id), "the database B made goes"
    assert_nil @w.store.app(app_id)[Hosting::Store::WAIVE_DROPPING], "the mark goes with the removal's last write"
    @w.time += 1100
    assert_equal "succeeded", @w.deploy!(digest: World::DIGEST, manifest: NO_DATABASE)["state"]
  end

  # The switch first (sixth review, finding 5). The competing grant, of
  # a deploy that does not use the database, is issued before the Waive
  # begins, so the Waive reads it as the app's newest and that part of
  # its mark's condition holds. The Waive is paused right before it
  # writes its mark; the deploy then goes live. Only the switch's record
  # refuses the mark; the Waive reads the app again, finds it has been
  # live, and drops nothing.
  def test_a_waive_drops_nothing_once_a_deploy_switched_before_its_mark
    app_id, waived = reserved_app_with_a_waived_database
    competing, started = started_deploy(World::THIRD_DIGEST, manifest: NO_DATABASE)
    removal = removal_paused_before_its_mark(waived)
    app = @w.store.app(app_id)
    assert_equal [competing["grant_id"], nil, nil],
                 app.values_at("latest_grant_id", Hosting::Store::LIVE_BEFORE, Hosting::Store::WAIVE_DROPPING)
    assert_equal "succeeded", run_deploy(started["deploy_id"])["state"]
    app = @w.store.app(app_id)
    assert_equal [competing["grant_id"], true], app.values_at("latest_grant_id", Hosting::Store::LIVE_BEFORE),
                 "the newest grant is the one the Waive read: only the switch changed the app"
    sent = @w.database.statements.length

    assert_equal :finished, removal.resume
    assert_equal "done", @w.store.grant(waived)["removal"]
    assert_includes @w.database.databases.keys, login(app_id), "the database stays with the app that has been live"
    refute(@w.database.statements.drop(sent).any? { |statement| statement.match?(/(DROP|ALTER) DATABASE/) })
    assert_equal ["live", nil], @w.store.app(app_id).values_at("state", Hosting::Store::WAIVE_DROPPING)
    assert(@w.lines.any? { |line| line["event"] == "waived_database_kept" && line["grant_id"] == waived && line["reason"] == "has_been_live" })
  end

  # --- The seventh review ------------------------------------------------------

  # An app that has never been live: grant A's deploy made the database
  # and the login, its migration stored a row, and it failed its health
  # check. Grant B, which asks for no database, is the app's newest, and
  # A is waived (its removal not yet run).
  def waived_maker_under_a_database_free_grant
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, ["1"])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.database.rows[login(app_id)] << "what A's migration stored"
    @w.time += 1100
    @w.grant(digest: World::OTHER_DIGEST, manifest: NO_DATABASE)
    assert_equal "deploy", waive(a_grant["grant_id"]).last.dig("removal", "scope")
    @w.functions.async.clear
    failing_versions(app_id, [])
    [app_id, a_grant["grant_id"]]
  end

  # Finding 1. The Waive is paused right before its mark; another
  # database-free grant is issued, so the mark is refused for the newest
  # grant alone. That is no sign that anything uses the database: the
  # Waive reads the app again, marks and drops. A later deploy with a
  # database gets a new one and never reads the row the owner waived.
  def test_a_mark_refused_for_a_newer_database_free_grant_is_tried_again
    app_id, waived = waived_maker_under_a_database_free_grant
    removal = removal_paused_before_its_mark(waived)
    assert_equal 201, @w.grant(digest: World::THIRD_DIGEST, manifest: NO_DATABASE).first
    assert_equal :finished, removal.resume
    assert_equal "done", @w.store.grant(waived)["removal"]
    refute_includes @w.database.databases.keys, login(app_id), "the waived database is not kept for nobody"
    refute_includes @w.database.roles.keys, login(app_id)

    @w.time += 1100
    assert_equal "succeeded", @w.deploy!(digest: World::DIGEST)["state"]
    assert live_version_connects?(app_id)
    assert_empty @w.database.rows[login(app_id)], "the later deploy's database holds nothing of A's"
  end

  # The Waive of grant A's deploy runs to its last write with each
  # pause given, and the block is called when that write is about to
  # be sent: after the Waive decided whether to keep the database.
  def removal_paused_at_its_last_write(grant_id)
    kv = @w.kv
    write_all = kv.method(:write_all)
    deps = @w.deps
    fiber = Fiber.new do
      Hosting::TeardownWorker.run(deps, { "remove_deploy" => grant_id })
      :finished
    rescue Hosting::RemovalUnfinished
      :unfinished
    end
    paused = false
    kv.define_singleton_method(:write_all) do |writes, **options|
      if !paused && Fiber.current == fiber && writes.any? { |write| write.dig(:set, "removal") == "done" }
        paused = true
        Fiber.yield(:paused)
      end
      write_all.call(writes, **options)
    end
    assert_equal :paused, fiber.resume
    yield
    fiber.resume
  ensure
    kv.define_singleton_method(:write_all, write_all)
  end

  # Eighth review, finding 1. An app that has never been live: grant A's
  # deploy made the database, its migration stored a row, and it failed.
  # Grant B asks for a database and has deployed nothing, so A's Waive
  # keeps the database for B. Between that choice and the Waive's last
  # write, grant C, which asks for none, is issued: the database would
  # be kept for nobody. The last write holds only while B is still the
  # newest grant and not revoked; refused, the Waive settles the
  # database again and drops it, and a later deploy with a database
  # gets an empty one.
  def test_a_database_kept_for_a_grant_a_newer_one_superseded_is_dropped
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, ["1"])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.database.rows[login(app_id)] << "what A's migration stored"
    @w.time += 1100
    _, b_grant = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal "deploy", waive(a_grant["grant_id"]).last.dig("removal", "scope")
    @w.functions.async.clear
    failing_versions(app_id, [])

    outcome = removal_paused_at_its_last_write(a_grant["grant_id"]) do
      assert(@w.lines.any? { |line| line["event"] == "waived_database_kept" && line["reason"] == "in_use" })
      assert_equal 201, @w.grant(digest: World::THIRD_DIGEST, manifest: NO_DATABASE).first
    end
    assert_equal :finished, outcome
    assert_equal "done", @w.store.grant(a_grant["grant_id"])["removal"]
    refute_includes @w.database.databases.keys, login(app_id), "the waived database is not kept for nobody"
    refute_equal b_grant["grant_id"], @w.store.app(app_id)["latest_grant_id"]

    @w.time += 1100
    assert_equal "succeeded", @w.deploy!(digest: World::DIGEST)["state"]
    assert live_version_connects?(app_id)
    assert_empty @w.database.rows[login(app_id)], "the later deploy's database holds nothing of A's"
  end

  # The same when the grant the database was kept for is revoked instead
  # (its own Waive has begun) before the last write: the database is
  # dropped, not kept for a grant that will never deploy.
  def test_a_database_kept_for_a_grant_revoked_meanwhile_is_dropped
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, ["1"])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    _, b_grant = @w.grant(digest: World::OTHER_DIGEST)
    waive(a_grant["grant_id"])
    @w.functions.async.clear

    outcome = removal_paused_at_its_last_write(a_grant["grant_id"]) { @w.store.revoke_grant(b_grant["grant_id"]) }
    assert_equal :finished, outcome
    assert_equal "done", @w.store.grant(a_grant["grant_id"])["removal"]
    refute_includes @w.database.databases.keys, login(app_id)
  end

  # The same when a newer grant that asks for a database arrives before
  # every last write: each is refused, the Waive settles again a few
  # times, and then leaves its removal running, with the database kept
  # and nothing recorded done; its next run decides again.
  def test_a_last_write_refused_every_time_leaves_the_removal_running
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, ["1"])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    @w.grant(digest: World::OTHER_DIGEST)
    waive(a_grant["grant_id"])
    @w.functions.async.clear
    kv = @w.kv
    world = @w
    write_all = kv.method(:write_all)
    digests = [World::THIRD_DIGEST, World::DIGEST, World::OTHER_DIGEST].cycle
    granting = false
    kv.define_singleton_method(:write_all) do |writes, **options|
      if !granting && writes.any? { |write| write.dig(:set, "removal") == "done" }
        granting = true
        world.grant(digest: digests.next)
        granting = false
      end
      write_all.call(writes, **options)
    end
    assert_raises(Hosting::RemovalUnfinished) { Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => a_grant["grant_id"] }) }
    kv.define_singleton_method(:write_all, write_all)
    assert_equal "running", @w.store.grant(a_grant["grant_id"])["removal"]
    assert_includes @w.database.databases.keys, login(app_id), "kept for the newest grant, which asks for it"
  end

  # The same when a grant arrives before every try: the removal is left
  # running, with nothing dropped and nothing recorded kept, and its
  # next run decides again.
  def test_a_mark_refused_every_time_leaves_the_removal_running
    app_id, waived = waived_maker_under_a_database_free_grant
    kv = @w.kv
    world = @w
    update = kv.method(:update)
    digests = [World::THIRD_DIGEST, World::DIGEST, World::OTHER_DIGEST].cycle
    granting = false
    kv.define_singleton_method(:update) do |table, key, **options|
      if !granting && options[:set]&.key?(Hosting::Store::WAIVE_DROPPING)
        granting = true
        world.grant(digest: digests.next, manifest: NO_DATABASE)
        granting = false
      end
      update.call(table, key, **options)
    end
    assert_raises(Hosting::RemovalUnfinished) { Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => waived }) }
    kv.define_singleton_method(:update, update)
    assert_equal "running", @w.store.grant(waived)["removal"]
    assert_includes @w.database.databases.keys, login(app_id)
    refute(@w.lines.any? { |line| line["event"] == "waived_database_kept" })

    @w.time += 1100
    Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => waived })
    assert_equal "done", @w.store.grant(waived)["removal"]
    refute_includes @w.database.databases.keys, login(app_id)
  end

  # Finding 2. The app is live on B, which uses no database, and A, which
  # does, is the version a Waive of B would put back. While a deploy
  # reads the versions that may serve, B is waived, A is put back and
  # B's record no longer leads to A. The read finds the serving version
  # changed and reads again: A's credential is among those kept.
  def test_the_versions_that_may_serve_are_read_again_when_the_serving_one_changed
    a = @w.deploy!
    app_id = a["app"]["app_id"]
    b = @w.deploy!(digest: World::OTHER_DIGEST, manifest: NO_DATABASE)
    assert_equal "succeeded", b["state"]
    stale = @w.store.app(app_id)
    assert_equal b["deploy_id"], stale["live_deploy_id"]
    kv = @w.kv
    get = kv.method(:get)
    key = { "pk" => "DEPLOY##{b["deploy_id"]}", "sk" => "DEPLOY" }
    test = self
    world = @w
    kv.define_singleton_method(:get) do |table, asked, **options|
      if asked == key
        kv.define_singleton_method(:get, get)
        test.waive(b["grant_id"])
        world.run_teardown_worker
        kv.update(:records, key, set: { "previous_retired" => true })
      end
      get.call(table, asked, **options)
    end
    urls = Hosting::DatabaseUse.urls(@w.deps, stale)
    kv.define_singleton_method(:get, get)
    assert_equal a["deploy_id"], @w.store.app(app_id)["live_deploy_id"], "A was put back meanwhile"
    live = function(app_id).dig(:versions, "1", :environment, "DATABASE_URL")
    assert_equal [live], urls, "the credential of the version that now serves is kept"
  end

  # Finding 3. A static site has no database lease. Grant A's deploy is
  # the only one ever live; grant B is the newest. Both are waived, and
  # each removal reads the other unfinished. The second last write is
  # refused, since another removal ended meanwhile, and decides again:
  # it takes the app, and the place is released.
  def test_two_waives_of_a_static_site_that_end_together_still_take_the_app
    static = { "stack" => "static_site" }
    a = @w.deploy!(manifest: static)
    app_id = a["app"]["app_id"]
    _, b = @w.grant(digest: World::OTHER_DIGEST, manifest: static)
    places = @w.store.account(World::ACCOUNT)["places"]
    assert_equal "deploy", waive(a["grant_id"]).last.dig("removal", "scope")
    assert_equal "deploy", waive(b["grant_id"]).last.dig("removal", "scope")
    @w.functions.async.clear
    kv = @w.kv
    write_all = kv.method(:write_all)
    deps = @w.deps
    first = Fiber.new do
      Hosting::TeardownWorker.run(deps, { "remove_deploy" => a["grant_id"] })
      :finished
    end
    paused = false
    kv.define_singleton_method(:write_all) do |writes, **options|
      if !paused && Fiber.current == first && writes.any? { |write| write[:set] && write[:set]["removal"] == "done" }
        paused = true
        Fiber.yield(:paused)
      end
      write_all.call(writes, **options)
    end
    assert_equal :paused, first.resume
    Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => b["grant_id"] })
    assert_equal ["done", "reserved"], [@w.store.grant(b["grant_id"])["removal"], @w.store.app(app_id)["state"]],
                 "B read A unfinished and took its own only"
    assert_equal :finished, first.resume
    kv.define_singleton_method(:write_all, write_all)
    assert_equal "done", @w.store.grant(a["grant_id"])["removal"]
    assert_equal "removed", @w.store.app(app_id)["state"], "the refused write decided again and took the app"
    assert_equal places - 1, @w.store.account(World::ACCOUNT)["places"]
  end

  # Finding 4. One app left two databases, and each drop takes 30
  # seconds. The guard asks the time before each drop, not once an app:
  # it drops one and leaves the other for the next minute.
  def test_the_guard_asks_the_time_before_each_drop_of_one_app
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    %w[998 999].each { |token| @w.database.execute("CREATE DATABASE making_app_#{id}_#{token} ALLOW_CONNECTIONS false") }
    database = @w.database
    world = @w
    execute = database.method(:execute)
    database.define_singleton_method(:execute) do |sql, **options|
      world.time += 30 if sql.include?("DROP DATABASE IF EXISTS making_")
      execute.call(sql, **options)
    end
    started = @w.time
    Hosting::Jobs.new(@w.deps).database_guard
    assert_equal 1, database.databases.keys.grep(/\Amaking_/).length, "the second drop was not begun"
    assert_operator @w.time - started, :<, 55
    refute(@w.lines.any? { |line| line["event"] == "database_leftovers_dropped" }, "an unfinished clean-up is not counted done")
    database.define_singleton_method(:execute, execute)
    @w.time += 60
    Hosting::Jobs.new(@w.deps).database_guard
    assert_empty database.databases.keys.grep(/\Amaking_/)
  end

  # Eighth review, finding 4. The guard renews an app's lease before each
  # drop of a leftover, and the renewal itself takes time. The time is
  # asked after it: a drop is given only what is left until REAP_END,
  # less the seconds the release keeps,
  # and none is begun once no clean-up may begin.
  def test_the_guard_asks_the_time_after_renewing_the_lease_and_bounds_the_drop
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    store = @w.store
    world = @w
    renew = store.method(:renew_database_lease)
    slow = nil
    renewals = 0
    # The holder's first renewal is the lease's own check (DatabaseLease.hold);
    # the second is the one before the drop.
    store.define_singleton_method(:renew_database_lease) do |*args, **options|
      renewals += 1
      world.time += slow if slow && renewals == 2
      renew.call(*args, **options)
    end
    # The fence's statements are given a timeout too; these are the drops'.
    drop_timeouts = -> { @w.database.timeouts.select { |sql, _| sql.start_with?("DROP DATABASE") } }

    @w.database.execute("CREATE DATABASE making_app_#{id}_998 ALLOW_CONNECTIONS false")
    slow = 8
    Hosting::Jobs.new(@w.deps).database_guard
    assert_empty @w.database.databases.keys.grep(/\Amaking_/)
    assert_equal [["DROP DATABASE IF EXISTS making_app_#{id}_998 WITH (FORCE)", Hosting::Jobs::REAP_END - Hosting::DatabaseLease::RELEASE_SECONDS - 8]],
                 drop_timeouts.call, "the drop is given what is left after the renewal"

    @w.database.execute("CREATE DATABASE making_app_#{id}_999 ALLOW_CONNECTIONS false")
    @w.database.timeouts.clear
    renewals = 0
    slow = Hosting::Jobs::REAP_BUDGET + 1
    @w.time += 60
    Hosting::Jobs.new(@w.deps).database_guard
    assert_equal ["making_app_#{id}_999"], @w.database.databases.keys.grep(/\Amaking_/), "no drop begun past the budget"
    assert_empty drop_timeouts.call
  ensure
    store.define_singleton_method(:renew_database_lease, renew)
  end

  # The time is also asked before the renewal: once a first drop has
  # used the budget, no lease is renewed for a second one that may not
  # begin. And the guard's clock starts before it asks CloudWatch whether
  # the cluster is awake, so a slow answer counts too.
  def test_the_guard_renews_no_lease_past_its_budget_and_counts_its_awake_read
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    %w[998 999].each { |token| @w.database.execute("CREATE DATABASE making_app_#{id}_#{token} ALLOW_CONNECTIONS false") }
    database = @w.database
    world = @w
    execute = database.method(:execute)
    dropped = false
    database.define_singleton_method(:execute) do |sql, **options|
      if sql.include?("DROP DATABASE IF EXISTS making_")
        world.time += 30
        dropped = true
      end
      execute.call(sql, **options)
    end
    store = @w.store
    renew = store.method(:renew_database_lease)
    late = 0
    store.define_singleton_method(:renew_database_lease) do |*args, **options|
      late += 1 if dropped
      renew.call(*args, **options)
    end
    Hosting::Jobs.new(@w.deps).database_guard
    assert_equal 1, database.databases.keys.grep(/\Amaking_/).length
    assert_equal 0, late, "no renewal after the budget was spent"
    database.define_singleton_method(:execute, execute)
    store.define_singleton_method(:renew_database_lease, renew)

    metrics = @w.metrics
    metrics.define_singleton_method(:database_state) do
      world.time += Hosting::Jobs::REAP_BUDGET + 1
      :awake
    end
    @w.time += 60
    Hosting::Jobs.new(@w.deps).database_guard
    assert_equal 1, database.databases.keys.grep(/\Amaking_/).length, "the awake read used the budget"
  end

  # The guard's lease is taken in time, but raising the database's fence
  # takes past the cut-off: the lease is not renewed, nothing is dropped,
  # and the fence's statements were themselves given only the time left.
  def test_the_guard_renews_no_lease_after_a_fence_that_crossed_its_cut_off
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    @w.database.execute("CREATE DATABASE making_app_#{id}_998 ALLOW_CONNECTIONS false")
    database = @w.database
    world = @w
    execute = database.method(:execute)
    fence_timeouts = []
    database.define_singleton_method(:execute) do |sql, **options|
      if sql.include?(Hosting::AppDatabase::FENCES) && !sql.start_with?("CREATE TABLE")
        fence_timeouts << options[:timeout]
        world.time += Hosting::Jobs::REAP_END
      end
      execute.call(sql, **options)
    end
    store = @w.store
    renew = store.method(:renew_database_lease)
    renewals = 0
    store.define_singleton_method(:renew_database_lease) do |*args, **options|
      renewals += 1
      renew.call(*args, **options)
    end
    Hosting::Jobs.new(@w.deps).database_guard
    database.define_singleton_method(:execute, execute)
    store.define_singleton_method(:renew_database_lease, renew)
    assert_equal 1, fence_timeouts.length
    assert_operator fence_timeouts.first.to_f, :>=, Hosting::AppDatabase::SHORTEST_DROP
    assert_operator fence_timeouts.first.to_f, :<=, Hosting::Jobs::REAP_END
    assert_equal 0, renewals, "no renewal after the fence crossed the cut-off"
    assert_equal 1, database.databases.keys.grep(/\Amaking_/).length
  end

  # The guard's clean-up keeps to its deadline end to end: a DROP of the
  # condemned database that ends with a second left begins no catalog
  # read of the unpublished ones; and every catalog read it makes, the
  # fence table's fallback included, is given only the time left.
  def test_the_guard_bounds_its_catalog_reads_and_begins_none_past_its_cut_off
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    database = @w.database
    database.execute("CREATE DATABASE dropping_app_#{id}")
    database.execute("CREATE DATABASE making_app_#{id}_998 ALLOW_CONNECTIONS false")
    database.execute(Hosting::AppDatabase::FENCE_TABLE)
    world = @w
    started = @w.time
    execute = database.method(:execute)
    sent = []
    database.define_singleton_method(:execute) do |sql, **options|
      # Made by another holder at once: the fence table's fallback reads the catalog.
      raise "made-up catalog collision" if sql == Hosting::AppDatabase::FENCE_TABLE
      sent << [sql, options[:timeout]]
      # The condemned database's drop ends one second before the cut-off.
      world.time = started + Hosting::Jobs::REAP_END - 1 if sql.start_with?("DROP DATABASE IF EXISTS dropping_")
      execute.call(sql, **options)
    end
    Hosting::Jobs.new(@w.deps).database_guard
    database.define_singleton_method(:execute, execute)
    under_lease = sent.drop_while { |sql, _| !sql.include?("pg_tables") }
    refute_empty under_lease, "the fence table's fallback read the catalog"
    untimed = under_lease.reject { |_, timeout| timeout }.map(&:first)
    assert_empty untimed, "every statement under the lease has a timeout"
    refute(sent.any? { |sql, _| sql.include?("starts_with(datname") }, "no read of the unpublished past the cut-off")
    assert_equal ["making_app_#{id}_998"], database.databases.keys.grep(/\Amaking_/)
  end

  # A slow look at whether the app may be worked on crosses the cut-off
  # before the lease is taken: no lease is taken.
  def test_the_guard_takes_no_lease_past_its_cut_off
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    @w.database.execute("CREATE DATABASE making_app_#{id}_998 ALLOW_CONNECTIONS false")
    store = @w.store
    world = @w
    started = @w.time
    app = store.method(:app)
    take = store.method(:take_database_lease)
    taken = 0
    store.define_singleton_method(:app) do |app_id|
      world.time = started + Hosting::Jobs::REAP_END - 1 if app_id == id
      app.call(app_id)
    end
    store.define_singleton_method(:take_database_lease) do |*args, **options|
      taken += 1
      take.call(*args, **options)
    end
    Hosting::Jobs.new(@w.deps).database_guard
    store.define_singleton_method(:app, app)
    store.define_singleton_method(:take_database_lease, take)
    assert_equal 0, taken
  end

  # The guard's look for leftovers is given only what is left until no
  # clean-up may begin, and one that answers past that takes no lease.
  def test_the_guard_bounds_its_look_for_leftovers_and_takes_no_lease_after_a_slow_one
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    database = @w.database
    database.execute("CREATE DATABASE making_app_#{id}_998 ALLOW_CONNECTIONS false")
    world = @w
    started = @w.time
    execute = database.method(:execute)
    looked = []
    database.define_singleton_method(:execute) do |sql, **options|
      if sql.include?("LIKE 'making")
        looked << options[:timeout]
        world.time = started + Hosting::Jobs::REAP_BUDGET + 1
      end
      execute.call(sql, **options)
    end
    store = @w.store
    take = store.method(:take_database_lease)
    taken = 0
    store.define_singleton_method(:take_database_lease) do |*args, **options|
      taken += 1
      take.call(*args, **options)
    end
    Hosting::Jobs.new(@w.deps).database_guard
    database.define_singleton_method(:execute, execute)
    store.define_singleton_method(:take_database_lease, take)
    assert_equal [Hosting::Jobs::REAP_BUDGET], looked
    assert_equal 0, taken
    assert_equal ["making_app_#{id}_998"], database.databases.keys.grep(/\Amaking_/)
  end

  # No look for leftovers begins once the guard's earlier work took
  # it past the time any clean-up may begin.
  def test_the_guard_begins_no_look_for_leftovers_past_its_cut_off
    database = @w.database
    world = @w
    started = @w.time
    execute = database.method(:execute)
    looked = 0
    database.define_singleton_method(:execute) do |sql, **options|
      world.time = started + Hosting::Jobs::REAP_BUDGET - 1 if sql.include?("pg_stat_activity")
      looked += 1 if sql.include?("LIKE 'making")
      execute.call(sql, **options)
    end
    Hosting::Jobs.new(@w.deps).database_guard
    database.define_singleton_method(:execute, execute)
    assert_equal 0, looked
  end

  # Every lease write of the guard has a timeout. The drops end early
  # enough to leave the release its own time, and a release that is slow
  # is given up and logged, the run going on.
  def test_the_guard_bounds_its_lease_writes_and_keeps_time_for_a_slow_release
    id = "aaaaaaaaaaab"
    @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
    database = @w.database
    database.execute("CREATE DATABASE dropping_app_#{id}")
    world = @w
    started = @w.time
    reserve = Hosting::DatabaseLease::RELEASE_SECONDS
    execute = database.method(:execute)
    drops = []
    database.define_singleton_method(:execute) do |sql, **options|
      if sql.start_with?("DROP DATABASE IF EXISTS dropping_")
        drops << options[:timeout]
        world.time = started + Hosting::Jobs::REAP_END - reserve
      end
      execute.call(sql, **options)
    end
    store = @w.store
    timeouts = Hash.new { |hash, name| hash[name] = [] }
    originals = %i[take_database_lease renew_database_lease release_database_lease].to_h do |name|
      original = store.method(name)
      store.define_singleton_method(name) do |*args, **options|
        timeouts[name] << options[:timeout]
        raise Timeout::Error, "made-up slow release" if name == :release_database_lease

        original.call(*args, **options)
      end
      [name, original]
    end
    Hosting::Jobs.new(@w.deps).database_guard
    database.define_singleton_method(:execute, execute)
    originals.each { |name, original| store.define_singleton_method(name, original) }
    assert_equal [Hosting::Jobs::REAP_END - reserve], drops
    assert_equal [Hosting::Jobs::REAP_END - reserve], timeouts[:take_database_lease]
    refute_empty timeouts[:renew_database_lease]
    assert(timeouts[:renew_database_lease].all? { |seconds| seconds && seconds <= Hosting::Jobs::REAP_END - reserve })
    assert_equal [reserve], timeouts[:release_database_lease]
    unreleased = @w.lines.find { |line| line["event"] == "database_lease_unreleased" }
    assert_equal [id, "Timeout::Error"], unreleased&.values_at("app_id", "error")
    refute database.databases.key?("dropping_app_#{id}")
  end

  # Finding 5. Two first deploys on a fresh cluster make the shared
  # fence table at once, and PostgreSQL fails one of them in its
  # catalog though the table is then there. That deploy goes on.
  def test_a_deploy_whose_making_of_the_fence_table_collided_goes_on
    database = @w.database
    execute = database.method(:execute)
    collided = false
    database.define_singleton_method(:execute) do |sql|
      result = execute.call(sql)
      if !collided && sql.start_with?("CREATE TABLE IF NOT EXISTS #{Hosting::AppDatabase::FENCES}")
        collided = true
        raise 'ERROR: duplicate key value violates unique constraint "pg_type_typname_nsp_index"'
      end
      result
    end
    assert_equal "succeeded", @w.deploy!["state"]
    assert collided
    database.define_singleton_method(:execute, execute)
    # A failure with no table there is still a failure.
    other = World.new
    other.database.fail_on = "CREATE TABLE IF NOT EXISTS #{Hosting::AppDatabase::FENCES}"
    assert_equal "database_failed", other.deploy!.dig("failure", "code")
  end

  # Sixth review, finding 3. An app that has never been live. Grant A's
  # deploy made the database and the login and failed; its Waive keeps
  # them for grant B, which asks for a database. Grant C, which does
  # not, is issued, and then B is waived. B made nothing and C keeps the
  # app, so B's Waive drops what the waived A made: nothing is left that
  # no grant uses.
  def test_a_waive_drops_what_an_earlier_waive_kept_for_it
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, ["1"])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    _, b_grant = @w.grant(digest: World::OTHER_DIGEST)
    waive(a_grant["grant_id"])
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(a_grant["grant_id"])["removal"]
    assert_includes @w.database.databases.keys, login(app_id), "kept for B"
    _, c_grant = @w.grant(digest: World::THIRD_DIGEST, manifest: NO_DATABASE)

    assert_equal "deploy", waive(b_grant["grant_id"]).last.dig("removal", "scope")
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(b_grant["grant_id"])["removal"]
    refute_includes @w.database.databases.keys, login(app_id)
    refute_includes @w.database.roles.keys, login(app_id)
    app = @w.store.app(app_id)
    assert_equal ["reserved", c_grant["grant_id"], nil, nil],
                 app.values_at("state", "latest_grant_id", Hosting::Store::DATABASE_MAKER, Hosting::Store::LOGIN_MAKER)
  end

  # Finding 4. The teardown function as deployed: it has no name to
  # invoke itself by (service.yaml) and no right to (roles.yaml).
  def teardown_deps
    functions = @w.functions
    invoke = functions.method(:invoke_async)
    functions.define_singleton_method(:invoke_async) do |name, payload, **options|
      raise "the teardown worker cannot invoke #{name.inspect}" if name.nil? || name == "leverage-hosting-teardown"
      invoke.call(name, payload, **options)
    end
    config = @w.deps.config.dup
    config.teardown_function_name = nil
    deps = @w.deps.dup
    deps.config = config
    [deps, -> { functions.define_singleton_method(:invoke_async, invoke) }]
  end

  # Two failed deploys of an app that has never been live, both waived;
  # the first removal has run. Returns the app's ID and the second grant.
  def last_waive_of_a_reserved_app
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    failing_versions(app_id, %w[1 2])
    assert_equal "health_check_failed", run_deploy(a["deploy_id"]).dig("failure", "code")
    @w.time += 1100
    b = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", b.dig("failure", "code")
    assert_equal "deploy", waive(a_grant["grant_id"]).last.dig("removal", "scope")
    assert_equal "deploy", waive(b["grant_id"]).last.dig("removal", "scope")
    @w.functions.async.clear
    Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => a_grant["grant_id"] })
    assert_equal ["done", "reserved"], [@w.store.grant(a_grant["grant_id"])["removal"], @w.store.app(app_id)["state"]]
    [app_id, b["grant_id"]]
  end

  # The removal's last write is carried out and its answer never comes.
  def losing_the_last_write
    kv = @w.kv
    write_all = kv.method(:write_all)
    lost = false
    kv.define_singleton_method(:write_all) do |writes, **options|
      result = write_all.call(writes, **options)
      if !lost && writes.any? { |write| write[:set] && write[:set]["removal"] == "done" }
        lost = true
        raise "made-up lost answer"
      end
      result
    end
    yield
    assert lost, "the removal's last write was never reached"
  ensure
    kv.define_singleton_method(:write_all, write_all)
  end

  def assert_app_gone(app_id)
    assert_equal "removed", @w.store.app(app_id)["state"]
    refute @w.functions.function_exists?(Hosting::Deployer.function_name(app_id))
    assert_empty @w.database.databases
    assert_empty @w.database.roles
  end

  # The last Waive of an app that has never been live takes the whole
  # app, in the teardown worker's own invocation: it asks no function.
  def test_the_last_waive_removes_the_app_in_the_teardown_workers_own_invocation
    app_id, last = last_waive_of_a_reserved_app
    places = @w.store.web_app_places_taken
    deps, restore = teardown_deps
    Hosting::TeardownWorker.run(deps, { "remove_deploy" => last })
    restore.call
    assert_equal "done", @w.store.grant(last)["removal"]
    assert_app_gone(app_id)
    assert_equal places - 1, @w.store.web_app_places_taken
    assert_empty @w.functions.async
  end

  # The answer to the last write is lost, so the worker stops. The one
  # transaction recorded the grant's removal done and the app removing:
  # a second delivery of the same event removes the app.
  def test_a_lost_answer_to_the_last_waives_last_write_is_finished_by_its_redelivery
    app_id, last = last_waive_of_a_reserved_app
    deps, restore = teardown_deps
    losing_the_last_write do
      assert_raises(RuntimeError) { Hosting::TeardownWorker.run(deps, { "remove_deploy" => last }) }
    end
    assert_equal %w[done removing], [@w.store.grant(last)["removal"], @w.store.app(app_id)["state"]],
                 "the removal of the app is owed, and recorded with the grant's"
    assert @w.functions.function_exists?(Hosting::Deployer.function_name(app_id))

    Hosting::TeardownWorker.run(deps, { "remove_deploy" => last })
    restore.call
    assert_app_gone(app_id)
  end

  # Sixth review, finding 2. A repeated Waive call that chose the
  # deploy's scope just before the last write: the grant's removal is
  # done, but the app's is owed, so the answer is not done until the
  # app is removed.
  def test_a_waive_is_not_answered_done_while_the_removal_of_the_app_is_owed
    app_id, last = last_waive_of_a_reserved_app
    stale = @w.store.app(app_id)
    deps, restore = teardown_deps
    losing_the_last_write do
      assert_raises(RuntimeError) { Hosting::TeardownWorker.run(deps, { "remove_deploy" => last }) }
    end
    restore.call
    remover = Hosting::Remover.new(@w.deps)
    remover.define_singleton_method(:whole_app?) { |*| false } # as it chose before the write
    outcome = remover.remove_deploy(stale, @w.store.grant(last))
    # The snapshot finds the app removing: the answer is the app's, never done.
    assert_equal({ scope: "app" }, outcome)

    status, body = waive(last)
    assert_equal [202, "app", "running"], [status, body.dig("removal", "scope"), body.dig("removal", "state")]
    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    status, body = waive(last)
    assert_equal [200, "done", "removed"], [status, body.dig("removal", "state"), body.dig("app", "state")]
  end

  # The same, with no second delivery: the hourly sweep finds the app
  # removing and starts its removal again.
  def test_a_lost_answer_to_the_last_waives_last_write_is_finished_by_the_sweep
    app_id, last = last_waive_of_a_reserved_app
    deps, restore = teardown_deps
    losing_the_last_write do
      assert_raises(RuntimeError) { Hosting::TeardownWorker.run(deps, { "remove_deploy" => last }) }
    end
    restore.call
    assert_equal "removing", @w.store.app(app_id)["state"]
    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    assert_equal [["leverage-hosting-teardown", { "remove_app" => app_id }, nil]], @w.functions.async
    deps, restore = teardown_deps
    @w.run_teardown_worker(deps: deps)
    restore.call
    assert_app_gone(app_id)
  end

  # Finding 3, the part that is not about formats: reading a deploy's
  # status fails a deploy no worker is left for. The owning app is read
  # first, so a deploy of an app this release may not work on is refused
  # with nothing written.
  def test_a_status_read_writes_nothing_to_a_deploy_of_an_app_of_another_format
    grant, queued = started_deploy(World::DIGEST)
    app_id = grant["app"]["app_id"]
    @w.functions.async.clear
    @w.time += Hosting::Store::DEPLOY_STALE_SECONDS + 60
    key = { "pk" => "DEPLOY##{queued["deploy_id"]}", "sk" => "DEPLOY" }
    before = @w.kv.get(:records, key)
    assert_equal "queued", before["state"]
    @w.kv.update(:records, app_key(app_id), set: { "format" => Hosting::Store::FORMAT + 1 })
    [["GET", "/v1/deploys/#{queued["deploy_id"]}", nil],
     ["POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST }]].each do |method, path, body|
      status = begin
        @w.call(method, path, body).first
      rescue Hosting::UnsupportedFormat
        500
      end
      assert_operator status, :>=, 500, "#{method} #{path}"
      assert_equal before, @w.kv.get(:records, key), "#{method} #{path} wrote nothing"
    end
    assert_empty @w.functions.async

    @w.kv.update(:records, app_key(app_id), set: { "format" => Hosting::Store::FORMAT })
    status, body = @w.call("GET", "/v1/deploys/#{queued["deploy_id"]}")
    assert_equal [200, "failed"], [status, body["state"]], "on an app of this format the read settles it, as before"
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
  # Third review, finding 5, and fourth review, findings 2 and 3: the
  # scheduled jobs read every row at once. After a rollback, an app a
  # newer release made (another format) is among them, with a deploy no
  # worker is left for, a Waive's removal that stopped, and lines in the
  # router's log. No job invokes it, writes to its record, fails its
  # deploy, starts its removal again or writes its daily figures. The
  # web app places cannot be recounted over it, so the count is closed:
  # a new web app is answered 503 until a recount succeeds.
  OTHER_TASK = "00000000-0000-4000-8000-000000000402".freeze
  OTHER_ACTION = "00000000-0000-4000-8000-000000000401".freeze

  def test_the_scheduled_jobs_leave_an_app_of_another_format_and_its_rows_alone
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    failing_versions(app_id, ["2"])
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    waive(failed["grant_id"]) # its removal is running, its worker never ran
    _, queued = started_deploy(World::THIRD_DIGEST) # no worker will run it
    @w.functions.async.clear
    @w.accounts.limits[World::ACCOUNT] = 3
    @w.kv.update(:records, app_key(app_id), set: { "format" => Hosting::Store::FORMAT + 1 })
    @w.logs.rows["datefloor"] = [{ "app" => app_id, "day" => "2026-12-01 00:00:00.000", "views" => "4", "wakeups" => "1", "errors" => "2" }]
    rows = lambda do
      [app_key(app_id), { "pk" => "DEPLOY##{queued["deploy_id"]}", "sk" => "DEPLOY" },
       { "pk" => "GRANT##{failed["grant_id"]}", "sk" => "GRANT" }].map { |key| @w.kv.get(:records, key) }
    end
    before = rows.call
    assert_equal %w[queued running], [before[1]["state"], before[2]["removal"]]
    jobs = Hosting::Jobs.new(@w.deps)
    @w.time += 7200
    oversized!(app_id)

    assert_equal 0, jobs.warm
    assert_raises(RuntimeError) { jobs.figures }
    jobs.database_guard
    jobs.sweep
    assert_equal before, rows.call, "nothing was written to the app, its deploy or its grant"
    assert_empty @w.kv.query(:figures, index: nil, key: { "app_id" => app_id }), "no daily figures were written"
    assert_empty @w.functions.async, "nothing was invoked or started again"
    assert_equal Hosting::AppDatabase::CONNECTION_LIMIT, @w.database.roles[login(app_id)][:limit]
    assert_raises(Hosting::UnsupportedFormat) { @w.store.apps_for_account(World::ACCOUNT) }
    assert_includes @w.lines, { "event" => "app_format_unsupported", "app_id" => app_id }

    refute @w.store.web_places_initialized?, "the count is closed"
    status, body = @w.grant(task: OTHER_TASK, action: OTHER_ACTION)
    assert_equal [503, "unavailable"], [status, body.dig("error", "code")]

    # The record is this format again (the newer release is back, or the
    # operator dealt with the row): the next figures recount, and admit.
    @w.kv.update(:records, app_key(app_id), set: { "format" => Hosting::Store::FORMAT })
    oversized!(app_id, over: false)
    jobs.figures
    assert @w.store.web_places_initialized?
    assert_equal 201, @w.grant(task: OTHER_TASK, action: OTHER_ACTION).first
  end

  # Fourth review, finding 3: the stack of a record of another format is
  # not read either. One whose stack this release cannot read still
  # closes the count.
  def test_a_record_of_another_format_closes_the_count_whatever_its_stack_says
    app_id = @w.deploy!["app"]["app_id"]
    @w.kv.update(:records, app_key(app_id), set: { "format" => Hosting::Store::FORMAT + 1, "stack" => "made-up-newer-stack" })
    assert_raises(RuntimeError) { Hosting::Jobs.new(@w.deps).figures }
    refute @w.store.web_places_initialized?
  end

  # Fourth review, finding 5: the guard reaps the leftovers of five apps
  # a pass. Apps it may not work on (another format) do not count toward
  # the five, so they never keep a sixth app's leftovers waiting.
  def test_leftovers_of_unsupported_apps_do_not_starve_another_apps
    stuck = ("b".."z").first(Hosting::Jobs::REAP_APPS).map do |letter|
      id = "aaaaaaaaaaa#{letter}"
      @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT + 1))
      @w.database.execute("CREATE DATABASE making_app_#{id}_1 ALLOW_CONNECTIONS false")
      "making_app_#{id}_1"
    end
    grant, started = started_deploy(World::DIGEST)
    app_id = grant["app"]["app_id"]
    die_at(/\ACREATE DATABASE/, :after) { run_deploy(started["deploy_id"]) }
    left = @w.database.databases.keys.grep(/\Amaking_#{login(app_id)}_/)
    refute_empty left
    @w.time += 1100
    Hosting::Jobs.new(@w.deps).database_guard
    assert_empty @w.database.databases.keys.grep(/\Amaking_#{login(app_id)}_/), "the sixth app's leftover is reaped"
    assert_equal stuck, @w.database.databases.keys.grep(/\Amaking_app_aaaaaaaaaa/), "the unsupported apps' are left"
  end

  # Fifth review, finding 6: only a clean-up that was carried out counts
  # toward the pass's five. Five apps whose drop fails every time never
  # keep a sixth app's leftovers waiting, whichever the pass begins with.
  def test_leftovers_whose_drop_keeps_failing_do_not_starve_another_apps
    stuck = ("b".."z").first(Hosting::Jobs::REAP_APPS).map do |letter|
      id = "aaaaaaaaaaa#{letter}"
      @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
      @w.database.execute("CREATE DATABASE making_app_#{id}_999 ALLOW_CONNECTIONS false")
      "making_app_#{id}_999"
    end
    grant, started = started_deploy(World::DIGEST)
    app_id = grant["app"]["app_id"]
    die_at(/\ACREATE DATABASE/, :after) { run_deploy(started["deploy_id"]) }
    refute_empty @w.database.databases.keys.grep(/\Amaking_#{login(app_id)}_/)
    @w.time += 1100
    @w.database.fail_on = "DROP DATABASE IF EXISTS making_app_aaaaaaaaaa"
    Hosting::Jobs.new(@w.deps).database_guard
    @w.database.fail_on = nil
    assert_empty @w.database.databases.keys.grep(/\Amaking_#{login(app_id)}_/), "the sixth app's leftover is reaped"
    assert_equal stuck, @w.database.databases.keys.grep(/\Amaking_app_aaaaaaaaaa/), "the failing drops left theirs"
    assert_equal Hosting::Jobs::REAP_APPS, @w.lines.count { |line| line["event"] == "database_close_failed" }
  end

  # Sixth review, finding 4: the guard ends the long statements before
  # anything else, and begins no clean-up later than REAP_BUDGET seconds
  # into its run, so slow drops never take the function past its 55
  # seconds or keep the long statements waiting.
  def test_slow_clean_ups_never_keep_the_guards_own_work_waiting
    3.times do |n|
      id = "aaaaaaaaaaa#{%w[b c d][n]}"
      @w.kv.put(:records, app_key(id).merge("app_id" => id, "state" => "reserved", "format" => Hosting::Store::FORMAT))
      @w.database.execute("CREATE DATABASE making_app_#{id}_999 ALLOW_CONNECTIONS false")
    end
    database = @w.database
    world = @w
    execute = database.method(:execute)
    database.define_singleton_method(:execute) do |sql, **options|
      world.time += 30 if sql.include?("DROP DATABASE IF EXISTS making_")
      execute.call(sql, **options)
    end
    database.statements.clear
    started = @w.time
    Hosting::Jobs.new(@w.deps).database_guard
    assert_match(/pg_terminate_backend.*usename LIKE/, database.statements.first, "the long statements are ended first")
    assert_equal 2, database.databases.keys.grep(/\Amaking_/).length, "one slow clean-up, and no other begun after it"
    assert_operator @w.time - started, :<, 55
  end
end
