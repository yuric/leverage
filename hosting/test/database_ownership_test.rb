require_relative "test_helper"
require_relative "support/interleaving"

# Who may make, open, close and drop an app's database and login, case by
# case, after the review of #299 (ADR 0035): an earlier release's drop in
# flight, a Waive's scope beside an earlier release's record, each of the
# login and the database tracked by its own maker, a database made only
# sealed and published under the lease, the password the live version
# holds, and the size cap under the lease. Every interleaving of two
# operations is DatabaseInterleavingTest's.
class DatabaseOwnershipTest < Minitest::Test
  NO_DATABASE = World::WEB_APP.merge("database" => false).freeze

  def setup
    @w = World.new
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

  # The versions named in failing fail their health check; every other
  # passes.
  def failing_versions(app_id, failing)
    @w.functions.handlers[Hosting::Deployer.function_name(app_id)] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => failing.include?(qualifier) ? 500 : 200, "headers" => {}, "body" => "" })
    end
  end

  def app_key(app_id)
    { "pk" => "APP##{app_id}", "sk" => "APP" }
  end

  # --- Finding 1: an earlier release's drop in flight -----------------------

  # The release before ADR 0035 marked a Waive's drop with
  # database_dropping_until and dropped the database under its own name
  # once the mark was written. While that mark has time left, no operation
  # of this release takes the database lease, so none reuses a database
  # such a drop may still take. (A worker of that release that paused past
  # its own mark is the drained cutover's: infra/hosted-apps/README.md.)
  def test_no_database_operation_begins_while_an_earlier_releases_drop_has_time_left
    app_id = @w.deploy!["app"]["app_id"]
    @w.kv.update(:records, app_key(app_id), set: { "database_dropping" => "grant_made-up",
                                                   "database_dropping_until" => @w.time.to_i + 300 })
    sent = @w.database.sent.length
    assert_raises(Hosting::DatabaseLease::Held) do
      Hosting::DatabaseLease.hold(@w.deps, app_id, "test", patience: 0) { flunk "the lease was taken" }
    end
    assert_equal sent, @w.database.sent.length, "nothing reached the cluster"
    @w.time += 301
    taken = false
    Hosting::DatabaseLease.hold(@w.deps, app_id, "test", patience: 0) { taken = true }
    assert taken, "the lease is taken once the earlier release's mark has passed"
  end

  # --- Finding 2: a Waive's scope beside an earlier release's record --------

  # The release before recorded grant B as the database's owner after B's
  # deploy found the database grant A's deploy made. The app is reserved
  # and its function is no other grant's. A Waive of B must not take the
  # whole app, and A's database, with it: no record of that release proves
  # which grant made the database.
  def test_a_waive_keeps_a_database_an_earlier_release_recorded_for_the_waived_grant
    _, b = @w.grant
    app_id = b["app"]["app_id"]
    @w.database.roles[login(app_id)] = { inherit: true, set: true }
    @w.database.databases[login(app_id)] = login(app_id)
    @w.kv.update(:records, app_key(app_id), set: { "database_grant_id" => b["grant_id"], "database_owner_confirmed" => true })
    status, body = waive(b["grant_id"])
    assert_equal "deploy", body.dig("removal", "scope"), "scoped to what B made (#{status} #{body})"
    @w.run_teardown_worker
    assert_includes @w.database.databases.keys, login(app_id), "A's database stays"
    refute_includes %w[removing removed], @w.store.app(app_id)["state"]
  end

  # --- Finding 6: one maker for each of the login and the database ----------

  # A live app with no database. Grant A's deploy made only the login and
  # failed; grant B's deploy made the database and failed its health
  # check. A Waive of B takes the database B made and keeps the login A
  # made, and its removal is done.
  def test_a_waive_takes_the_database_its_grant_made_beside_a_login_another_grant_made
    first = @w.deploy!(manifest: NO_DATABASE)
    app_id = first["app"]["app_id"]
    _, a = started_deploy(World::OTHER_DIGEST)
    @w.database.fail_on = "CREATE DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    assert_includes @w.database.roles.keys, login(app_id), "A made the login"
    refute_includes @w.database.databases.keys, login(app_id)

    failing_versions(app_id, ["2"])
    b_grant, b = started_deploy(World::THIRD_DIGEST)
    assert_equal "health_check_failed", run_deploy(b["deploy_id"]).dig("failure", "code")
    assert_includes @w.database.databases.keys, login(app_id), "B made the database"

    waive(b_grant["grant_id"])
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(b_grant["grant_id"])["removal"]
    refute_includes @w.database.databases.keys, login(app_id), "the database B made goes"
    assert_includes @w.database.roles.keys, login(app_id), "the login A made stays"
    assert_equal ["live", first["deploy_id"]], @w.store.app(app_id).values_at("state", "live_deploy_id")
  end

  # --- Finding 3: a database made after its Waive was done -----------------

  # Every database is made under a name of its own attempt, sealed (no
  # connection allowed), and published under the app's name by a fenced
  # rename: a worker whose CREATE DATABASE lands after a newer holder
  # took the lease makes only a sealed database no one can reach and no
  # one can publish, which the next holder drops.
  def test_a_database_made_by_a_fenced_out_worker_is_sealed_unpublished_and_dropped_by_the_next_holder
    app_id = @w.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
    database = Hosting::AppDatabase.new(@w.database)
    stale = nil
    Hosting::DatabaseLease.hold(@w.deps, app_id, "stale") { |lease| stale = lease.token }
    Hosting::DatabaseLease.hold(@w.deps, app_id, "newer") { |lease| database.ensure!(app_id, "made-up-password-1", lease: lease) }
    # The stale holder's CREATE DATABASE, sent before the newer holder
    # took the lease, lands now.
    unpublished = Hosting::AppDatabase.unpublished(app_id, stale)
    @w.database.execute(Hosting::AppDatabase.create_sealed(unpublished, login(app_id)))
    refute @w.database.connectable?(unpublished), "sealed"
    assert_raises(RuntimeError) do
      @w.database.execute(Hosting::AppDatabase.fenced(login(app_id), stale, "ALTER DATABASE #{unpublished} RENAME TO #{login(app_id)}"))
    end
    Hosting::DatabaseLease.hold(@w.deps, app_id, "next") { |lease| database.ensure!(app_id, "made-up-password-1", lease: lease) }
    assert_equal [login(app_id)], @w.database.databases.keys, "the stale database is gone"
    assert @w.database.connectable?(login(app_id))
  end

  # --- Finding 4: the live version's password -------------------------------

  # The app is live on its database. A redeploy without one publishes a
  # version with no DATABASE_URL and fails its health check, so the
  # function's unqualified configuration has none. The next deploy with a
  # database also fails its health check. The live version's password
  # still opens the login: the password is read from the live version.
  def test_a_redeploy_keeps_the_password_the_live_version_holds
    il = Interleaving.new(@w)
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    failing_versions(app_id, %w[2 3])
    assert_equal "health_check_failed", @w.deploy!(digest: World::OTHER_DIGEST, manifest: NO_DATABASE).dig("failure", "code")
    assert_equal "health_check_failed", @w.deploy!(digest: World::THIRD_DIGEST).dig("failure", "code")
    assert_equal first["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
    il.check_final
    assert_empty il.violations
  end

  # --- Finding 5: the size cap under the lease ------------------------------

  def oversized!(app_id)
    @w.database.sizes[login(app_id)] = Hosting::AppDatabase::SIZE_LIMIT + 1
    @w.metrics.database_state = :awake
  end

  def connection_limits(app_id)
    @w.database.statements.grep(/\AALTER ROLE #{login(app_id)} CONNECTION LIMIT (\d+)\z/) { Regexp.last_match(1).to_i }
  end

  # Runs block once, just after the first statement matching pattern.
  def after_statement(pattern, &block)
    database = @w.database
    original = database.method(:execute)
    fired = false
    database.define_singleton_method(:execute) do |sql|
      result = original.call(sql)
      if !fired && Fakes::Database.inner(sql).match?(pattern)
        fired = true
        block.call
      end
      result
    end
  end

  # A redeploy is under way when the minute guard finds the database over
  # the cap. The guard closes nothing while the deploy holds the lease;
  # once the deploy ends, the next guard closes it and records it full.
  def test_the_minute_guard_closes_a_database_a_deploy_reopened
    app_id = @w.deploy!["app"]["app_id"]
    oversized!(app_id)
    after_statement(/\AALTER ROLE app_\w+ WITH /) { Hosting::Jobs.new(@w.deps).database_guard }
    assert_equal "succeeded", @w.deploy!(digest: World::OTHER_DIGEST)["state"]
    Hosting::Jobs.new(@w.deps).database_guard
    assert_equal 0, connection_limits(app_id).last, "closed"
    assert_equal true, @w.store.app(app_id)["database_full"]
  end

  # The same with the hourly figures.
  def test_the_hourly_figures_close_a_database_a_deploy_reopened
    app_id = @w.deploy!["app"]["app_id"]
    oversized!(app_id)
    after_statement(/\AALTER ROLE app_\w+ WITH /) { Hosting::Jobs.new(@w.deps).figures }
    assert_equal "succeeded", @w.deploy!(digest: World::OTHER_DIGEST)["state"]
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 0, connection_limits(app_id).last, "closed"
    assert_equal true, @w.store.app(app_id)["database_full"]
  end

  # And the figures open it again, under the lease, once it is under the
  # cap.
  def test_the_hourly_figures_open_a_database_under_the_cap_again
    app_id = @w.deploy!["app"]["app_id"]
    oversized!(app_id)
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [0, true], [connection_limits(app_id).last, @w.store.app(app_id)["database_full"]]
    @w.database.sizes[login(app_id)] = 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [Hosting::AppDatabase::CONNECTION_LIMIT, false],
                 [connection_limits(app_id).last, @w.store.app(app_id)["database_full"]]
  end
end
