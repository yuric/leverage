require_relative "test_helper"
require_relative "support/interleaving"

# Every interleaving of two operations on one app's database: the first is
# paused before each of its calls to the records or the database in turn,
# for no time or for longer than any lease or hold it took, while the
# second runs to completion (support/interleaving.rb, and its three
# invariants). The pairs: two deploys, a deploy and the Waive of its
# grant, a Waive's removal and its own redelivery followed by a new
# deploy, and a Waive's drop and a new deploy either way round
# (hosting-api.md, "The app's database").
class DatabaseInterleavingTest < Minitest::Test
  NO_DATABASE = World::WEB_APP.merge("database" => false).freeze
  # Longer than every lease, hold and mark a worker takes: the paused
  # worker is one whose time ran out while it was stopped.
  PAUSES = [0, 1000].freeze
  Actor = Interleaving::Actor

  def started_deploy(world, digest, manifest: World::WEB_APP)
    _, grant = world.grant(digest: digest, manifest: manifest)
    world.registry.push(grant["app"]["app_id"], digest)
    _, started = world.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    [grant, started]
  end

  def deploy_worker(world, deploy)
    Hosting::Deployer.new(world.deps).run(deploy["deploy_id"])
  end

  def waive(world, grant_id)
    world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
               { "action_id" => World::ACTION, "grant_id" => grant_id })
  end

  # Version `failing` of the app fails its health check; every other passes.
  def failing_version(world, app_id, failing)
    world.functions.handlers[Hosting::Deployer.function_name(app_id)] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => qualifier == failing ? 500 : 200, "headers" => {}, "body" => "" })
    end
  end

  # A new grant's deploy, run to completion as its own actor.
  def new_deploy(world, il, digest)
    grant, started = started_deploy(world, digest)
    il.as(Actor.new(:deploy, grant["grant_id"])) { deploy_worker(world, started) }
  end

  # Every pause point of first, for each pause; the violations found, with
  # where the first was paused.
  def explore(setup, first, second)
    found = []
    tried = 0
    PAUSES.each do |pause|
      (1..).each do |pause_at|
        world = World.new
        il = Interleaving.new(world)
        context = setup.call(world, il)
        actor, operation = first.call(world, context, il)
        break unless il.run(actor, operation, pause_at: pause_at, pause_seconds: pause) { second.call(world, context, il) }
        tried += 1
        il.run_teardown_jobs
        il.finish_and_check
        il.violations.uniq.each { |violation| found << "#{violation} (paused #{pause} s before #{il.paused_at})" }
      end
    end
    assert_operator tried, :>, 10, "the first operation was paused at too few points"
    found.uniq
  end

  def assert_holds(found)
    assert_empty found, "#{found.length} interleavings broke an invariant:\n#{found.first(12).join("\n")}"
  end

  # --- deploy / deploy ------------------------------------------------------

  # Grant A's first deploy of the app, paused anywhere, while grant B is
  # issued and B's deploy makes the database and goes live (finding 3 of
  # the review of #295: a superseded worker gave the live login its own
  # password).
  def test_two_deploys_of_a_new_app
    setup = lambda do |world, _il|
      grant, started = started_deploy(world, World::DIGEST)
      { a: grant, a_deploy: started }
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    second = ->(world, _c, il) { new_deploy(world, il, World::OTHER_DIGEST) }
    assert_holds explore(setup, first, second)
  end

  # The same on an app already live on its database.
  def test_two_redeploys_of_an_app_live_on_its_database
    setup = lambda do |world, _il|
      world.deploy!
      grant, started = started_deploy(world, World::OTHER_DIGEST)
      { a: grant, a_deploy: started }
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    second = ->(world, _c, il) { new_deploy(world, il, World::THIRD_DIGEST) }
    assert_holds explore(setup, first, second)
  end

  # --- deploy / Waive -------------------------------------------------------

  # A live app with no database; grant G's deploy adds one and is paused
  # anywhere while G is waived and the Waive's removal runs (finding 6: a
  # Waive reported done before its worker made the database).
  def test_a_deploy_and_the_waive_of_its_grant
    setup = lambda do |world, _il|
      world.deploy!(manifest: NO_DATABASE)
      grant, started = started_deploy(world, World::OTHER_DIGEST)
      { g: grant, g_deploy: started }
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:g]["grant_id"]), -> { deploy_worker(world, c[:g_deploy]) }] }
    second = lambda do |world, c, il|
      waive(world, c[:g]["grant_id"])
      il.run_teardown_jobs
    end
    assert_holds explore(setup, first, second)
  end

  # Finding 3 of the review of #299: the same, but a newer grant is
  # issued before the Waive, so the Waive keeps the login (the newer
  # grant may use it) and records its removal done; the paused worker
  # then resumes into its CREATE DATABASE. Nothing it makes after the
  # Waive was done may be reachable under the app's name.
  def test_a_deploy_and_the_waive_of_its_grant_once_a_newer_grant_is_issued
    setup = lambda do |world, _il|
      world.deploy!(manifest: NO_DATABASE)
      grant, started = started_deploy(world, World::OTHER_DIGEST)
      { g: grant, g_deploy: started }
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:g]["grant_id"]), -> { deploy_worker(world, c[:g_deploy]) }] }
    second = lambda do |world, c, il|
      world.grant(digest: World::THIRD_DIGEST)
      waive(world, c[:g]["grant_id"])
      il.run_teardown_jobs
    end
    assert_holds explore(setup, first, second)
  end

  # --- Waive / its redelivery -----------------------------------------------

  # A live app with no database; grant G's deploy made one and failed its
  # health check, and G is waived. The Waive's removal is paused anywhere
  # while a second delivery of it runs to completion and a new grant's
  # deploy makes the database again and goes live on it (finding 2: the
  # first delivery then dropped the live database).
  def waived_failed_deploy(world, il)
    first = world.deploy!(manifest: NO_DATABASE)
    failing_version(world, first["app"]["app_id"], "2")
    failed = world.deploy!(digest: World::OTHER_DIGEST)
    raise "not failed: #{failed}" unless failed.dig("failure", "code") == "health_check_failed"
    il.made(Hosting::AppDatabase.login(first["app"]["app_id"]), Actor.new(:deploy, failed["grant_id"]))
    failing_version(world, first["app"]["app_id"], nil)
    waive(world, failed["grant_id"])
    world.functions.async.clear
    { g: failed["grant_id"] }
  end

  def removal_of(world, grant_id)
    -> { Hosting::TeardownWorker.run(world.deps, { "remove_deploy" => grant_id }) }
  end

  def test_a_waive_and_its_redelivery_then_a_new_deploy
    first = ->(world, c, _il) { [Actor.new(:waive, c[:g]), removal_of(world, c[:g])] }
    second = lambda do |world, c, il|
      il.as(Actor.new(:waive, c[:g])) { removal_of(world, c[:g]).call }
      new_deploy(world, il, World::THIRD_DIGEST)
    end
    assert_holds explore(method(:waived_failed_deploy), first, second)
  end

  # --- a drop and a new deploy ----------------------------------------------

  # The Waive's removal, paused anywhere, while a new grant's deploy makes
  # the database and goes live (a drop tried again after a new deploy).
  def test_a_waives_drop_paused_across_a_new_deploy
    first = ->(world, c, _il) { [Actor.new(:waive, c[:g]), removal_of(world, c[:g])] }
    second = ->(world, _c, il) { new_deploy(world, il, World::THIRD_DIGEST) }
    assert_holds explore(method(:waived_failed_deploy), first, second)
  end

  # The new grant's deploy, paused anywhere, while the Waive's removal runs.
  def test_a_new_deploy_paused_across_a_waives_drop
    setup = lambda do |world, il|
      context = waived_failed_deploy(world, il)
      grant, started = started_deploy(world, World::THIRD_DIGEST)
      context.merge(h: grant, h_deploy: started)
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:h]["grant_id"]), -> { deploy_worker(world, c[:h_deploy]) }] }
    second = ->(world, c, il) { il.as(Actor.new(:waive, c[:g])) { removal_of(world, c[:g]).call } }
    assert_holds explore(setup, first, second)
  end

  # --- the harness itself ----------------------------------------------------

  # Finding 8 of the review of #299: a teardown that always raised left
  # the earlier live app intact and ran no forbidden statement, so every
  # interleaving passed with its removal still running. A crash and an
  # unfinished removal are now violations of their own.
  def test_the_harness_fails_a_removal_that_crashes
    world = World.new
    il = Interleaving.new(world)
    context = waived_failed_deploy(world, il)
    # Every database operation fails at its first statement, every time.
    world.database.fail_on = "CREATE TABLE IF NOT EXISTS #{Hosting::AppDatabase::FENCES}"
    il.as(Actor.new(:waive, context[:g])) { il.outcome { removal_of(world, context[:g]).call } }
    il.finish_and_check
    assert(il.violations.any? { |violation| violation.start_with?("crash: waive") }, il.violations.inspect)
    assert(il.violations.any? { |violation| violation.start_with?("finished: the removal of grant") }, il.violations.inspect)
  end

  # --- an ownership record no deploy of this release wrote ------------------

  # Finding 1 of the review of #295: grant A made the database and went
  # live on it; B went live without one; the release before recorded A as
  # a grant with no confirmed mark. C's deploy reuses the database and
  # fails its health check. A Waive of C must not drop A's data.
  def test_a_waive_never_drops_a_database_an_older_record_names
    world = World.new
    a = world.deploy!
    app_id = a["app"]["app_id"]
    world.deploy!(digest: World::OTHER_DIGEST, manifest: NO_DATABASE)
    world.kv.update(:records, { "pk" => "APP##{app_id}", "sk" => "APP" },
                    set: { "database_grant_id" => a["grant_id"] },
                    remove: %w[database_maker database_owner_confirmed database_creator])
    il = Interleaving.new(world)
    il.made(Hosting::AppDatabase.login(app_id), Actor.new(:deploy, a["grant_id"]))
    failing_version(world, app_id, "3")
    c_grant, c = started_deploy(world, World::THIRD_DIGEST)
    il.as(Actor.new(:deploy, c_grant["grant_id"])) { deploy_worker(world, c) }
    assert_equal "failed", world.store.deploy(c["deploy_id"])["state"]
    waive(world, c_grant["grant_id"])
    il.run_teardown_jobs
    il.finish_and_check
    assert_includes world.database.databases.keys, Hosting::AppDatabase.login(app_id), "A's database stays"
    assert_empty il.violations
  end
end
