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

  # The first deploy of an app publishes its version and its worker dies
  # in the health check. The worker's second delivery reuses the version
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
end
