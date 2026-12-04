require_relative "test_helper"
require_relative "support/interleaving"

# Every interleaving of two operations on one app's database: the first is
# paused before each of its calls to the records or the database in turn,
# for no time, for longer than a lease, or for longer than any hold or
# mark it took, while the second runs to completion
# (support/interleaving.rb, and its invariants). The operations: a
# deploy's database step, its second delivery, a Waive's removal, a
# removal of the whole app, the size cap's close and open, and the
# repair of a deploy found running another image, which changes which
# version serves. Then every operation is stopped at each of its calls in
# turn, before the call (the process ended) and after it (its answer was
# lost), and run again as Lambda's retry does (hosting-api.md, "The
# app's database").
class DatabaseInterleavingTest < Minitest::Test
  NO_DATABASE = World::WEB_APP.merge("database" => false).freeze
  # Longer than every lease, hold and mark a worker takes: the paused
  # worker is one whose time ran out while it was stopped.
  PAUSES = [0, 300, 1000].freeze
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

  # Version `failing` of the app fails its health check; every other
  # answers as the fake app does, which opens its database first.
  def failing_version(world, app_id, failing)
    name = Hosting::Deployer.function_name(app_id)
    functions = world.functions
    functions.handlers[name] = lambda do |payload, qualifier, _timeout|
      if qualifier == failing && payload != Hosting::AppEvents::MIGRATE
        next JSON.generate({ "statusCode" => 500, "headers" => {}, "body" => "" })
      end
      functions.healthy_app(payload, qualifier, name)
    end
  end

  # A new grant's deploy, run to completion as its own actor.
  def new_deploy(world, il, digest)
    grant, started = started_deploy(world, digest)
    il.as(Actor.new(:deploy, grant["grant_id"])) { deploy_worker(world, started) }
  end

  # Every pause point of first, for each pause; the violations found, with
  # where the first was paused.
  def explore(setup, first, second, check: ->(_world, _context) { [] })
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
        (il.violations + check.call(world, context)).uniq.each do |violation|
          found << "#{violation} (paused #{pause} s before #{il.paused_at})"
        end
      end
    end
    assert_operator tried, :>, 10, "the first operation was paused at too few points"
    found.uniq
  end

  # Every call of an operation, stopped there: before the call (the
  # process ended) and after it (its answer was lost). Then every lease
  # and hold passes and recover runs what Lambda's retry and the owner do
  # next; it returns what it found wrong itself.
  def explore_crashes(setup, operation, recover)
    found = []
    tried = 0
    [false, true].each do |after|
      (1..).each do |crash_at|
        world = World.new
        il = Interleaving.new(world)
        context = setup.call(world, il)
        actor, run = operation.call(world, context, il)
        break unless il.crash(actor, run, crash_at: crash_at, after: after)
        tried += 1
        where = "(stopped #{after ? "after" : "before"} #{il.crashed_at})"
        world.time += 1000
        Array(recover.call(world, context, il)).each { |problem| found << "#{problem} #{where}" }
        il.run_teardown_jobs
        il.finish_and_check
        il.violations.uniq.each { |violation| found << "#{violation} #{where}" }
      end
    end
    assert_operator tried, :>, 10, "the operation was stopped at too few points"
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

  # --- a Waive on an app that never went live ---------------------------------

  # Grant A's deploy made only the login; grant B's made the database and
  # failed its health check; B is waived (finding 6 of the second review
  # of #299). B's removal, paused anywhere, while a new grant's deploy
  # goes live on the database.
  def reserved_app_with_two_makers(world, il)
    a_grant, a = started_deploy(world, World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    world.database.fail_on = "CREATE DATABASE"
    il.as(Actor.new(:deploy, a_grant["grant_id"])) { deploy_worker(world, a) }
    world.database.fail_on = nil
    world.time += 1100
    failing_version(world, app_id, "1")
    b_grant, b = started_deploy(world, World::OTHER_DIGEST)
    il.as(Actor.new(:deploy, b_grant["grant_id"])) { deploy_worker(world, b) }
    raise "B did not fail" unless world.store.deploy(b["deploy_id"]).dig("failure", "code") == "health_check_failed"
    failing_version(world, app_id, nil)
    waive(world, b_grant["grant_id"])
    world.functions.async.clear
    { g: b_grant["grant_id"], app_id: app_id }
  end

  def test_a_waive_on_a_reserved_app_paused_across_a_new_deploy
    first = ->(world, c, _il) { [Actor.new(:waive, c[:g]), removal_of(world, c[:g])] }
    second = ->(world, _c, il) { new_deploy(world, il, World::THIRD_DIGEST) }
    assert_holds explore(method(:reserved_app_with_two_makers), first, second)
  end

  # Fifth review of #299, findings 1 and 2 (ADR 0035, item 5): the same
  # Waive, which drops the database B made, and a new grant's deploy that
  # goes live, each paused anywhere across the other, for a deploy that
  # uses the database and for one that does not. Either the Waive's mark
  # is written first, and the deploy does not switch while it is there,
  # or the switch is, and the Waive drops nothing (the invariant "been
  # live"). The deploy succeeds or fails for a reason to deploy again.
  def deploy_and_waive_on_a_reserved_app(manifest, paused)
    setup = lambda do |world, il|
      context = reserved_app_with_two_makers(world, il)
      grant, started = started_deploy(world, World::THIRD_DIGEST, manifest: manifest)
      context.merge(h: grant, h_deploy: started)
    end
    deploy = ->(world, c) { -> { deploy_worker(world, c[:h_deploy]) } }
    first, second =
      if paused == :deploy
        [->(world, c, _il) { [Actor.new(:deploy, c[:h]["grant_id"]), deploy.call(world, c)] },
         ->(world, c, il) { il.as(Actor.new(:waive, c[:g])) { removal_of(world, c[:g]).call } }]
      else
        [->(world, c, _il) { [Actor.new(:waive, c[:g]), removal_of(world, c[:g])] },
         ->(world, c, il) { il.as(Actor.new(:deploy, c[:h]["grant_id"])) { deploy.call(world, c).call } }]
      end
    check = lambda do |world, c|
      app = world.store.app(c[:app_id])
      ended = world.store.deploy(c[:h_deploy]["deploy_id"])
      problems = []
      problems << "kept: the Waive took the app (#{app["state"]})" if %w[removing removed].include?(app["state"])
      problems << "kept: the Waive's mark is left" if app[Hosting::Store::WAIVE_DROPPING]
      unless ended["state"] == "succeeded" || %w[internal database_failed].include?(ended.dig("failure", "code"))
        problems << "kept: the deploy ended #{ended["state"]} #{ended.dig("failure", "code")}"
      end
      if app["state"] == "live" && manifest["database"] && !world.database.databases.key?(Hosting::AppDatabase.login(c[:app_id]))
        problems << "kept: the live app's database is gone"
      end
      problems + credential_failure(world)
    end
    assert_holds explore(setup, first, second, check: check)
  end

  def test_a_deploy_with_a_database_paused_across_a_waive_on_a_reserved_app
    deploy_and_waive_on_a_reserved_app(World::WEB_APP, :deploy)
  end

  def test_a_deploy_without_a_database_paused_across_a_waive_on_a_reserved_app
    deploy_and_waive_on_a_reserved_app(NO_DATABASE, :deploy)
  end

  def test_a_waive_on_a_reserved_app_paused_across_a_deploy_without_a_database
    deploy_and_waive_on_a_reserved_app(NO_DATABASE, :waive)
  end

  # That Waive's removal stopped anywhere and run again; a new deploy
  # then goes live.
  def test_a_waive_on_a_reserved_app_stopped_anywhere
    operation = ->(world, c, _il) { [Actor.new(:waive, c[:g]), removal_of(world, c[:g])] }
    recover = lambda do |world, c, il|
      il.as(Actor.new(:waive, c[:g])) { il.outcome { removal_of(world, c[:g]).call } }
      il.finish_and_check
      goes_live(world, il, World::THIRD_DIGEST)
    end
    assert_holds explore_crashes(method(:reserved_app_with_two_makers), operation, recover)
  end

  # Third review of #299, finding 1: a new app, never live. Grant A's
  # deploy made the function, the login and the database and failed its
  # health check. Grant B's deploy, which reuses them, is paused anywhere
  # while A is waived and the Waive's removal runs. The Waive takes A's
  # deploy only: the app and the database B uses, or has yet to use,
  # stay, and B goes live unless its pause took it past its deadline or
  # the Waive took the lease from its database step.
  def test_a_newer_deploy_paused_across_the_waive_of_the_grant_that_made_everything
    setup = lambda do |world, il|
      a_grant, a = started_deploy(world, World::DIGEST)
      app_id = a_grant["app"]["app_id"]
      failing_version(world, app_id, "1")
      il.as(Actor.new(:deploy, a_grant["grant_id"])) { deploy_worker(world, a) }
      raise "A did not fail" unless world.store.deploy(a["deploy_id"]).dig("failure", "code") == "health_check_failed"
      world.time += 1100
      b_grant, b = started_deploy(world, World::OTHER_DIGEST)
      { a: a_grant, b: b_grant, b_deploy: b, app_id: app_id }
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:b]["grant_id"]), -> { deploy_worker(world, c[:b_deploy]) }] }
    second = lambda do |world, c, il|
      waive(world, c[:a]["grant_id"])
      il.run_teardown_jobs
    end
    check = lambda do |world, c|
      app = world.store.app(c[:app_id])
      deploy = world.store.deploy(c[:b_deploy]["deploy_id"])
      problems = []
      problems << "kept: the Waive of A took the app (#{app["state"]})" if %w[removing removed].include?(app["state"])
      problems << "kept: the database B uses is gone" unless world.database.databases.key?(Hosting::AppDatabase.login(c[:app_id]))
      # B may fail for its deadline, or because the Waive's settling took
      # the lease from its database step (deploy again); never otherwise.
      unless deploy["state"] == "succeeded" || %w[internal database_failed].include?(deploy.dig("failure", "code"))
        problems << "kept: B ended #{deploy["state"]} #{deploy.dig("failure", "code")}"
      end
      problems + credential_failure(world)
    end
    assert_holds explore(setup, first, second, check: check)
  end

  # --- a deploy and its own second delivery -----------------------------------

  # A deploy worker paused anywhere while a second delivery of the same
  # deploy runs: nothing while the first still holds the deploy, the
  # whole deploy once its hold has passed (finding 4 of the second
  # review: the second delivery gave the login a new password and reused
  # the version the first had published).
  def test_a_deploy_and_its_second_delivery
    setup = lambda do |world, _il|
      grant, started = started_deploy(world, World::DIGEST)
      { a: grant, a_deploy: started }
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    second = ->(world, c, il) { il.as(Actor.new(:deploy, c[:a]["grant_id"])) { deploy_worker(world, c[:a_deploy]) } }
    assert_holds explore(setup, first, second, check: ->(world, c) { credential_failure(world, c[:a_deploy]) })
  end

  # A version that could not open its database when it migrated or was
  # checked: the hosting service broke its credential. (Judged by the
  # refused connection, not by the deploy's failure code, which a lost
  # answer of the record store gives too.)
  def credential_failure(world, _started = nil)
    world.refused.empty? ? [] : ["credential: #{world.refused.size} connections of a version were refused"]
  end

  # --- a repair of a wrong image and a deploy ---------------------------------

  # The app is live on version 1 and its database; a redeploy switched
  # and its version runs another image. Its repair withdraws the route
  # and puts version 1 back, and between the two the app names no live
  # version (finding 4 of the second review).
  def switched_onto_a_wrong_image(world, il)
    first = world.deploy!
    app_id = first["app"]["app_id"]
    grant, started = started_deploy(world, World::OTHER_DIGEST)
    signer = world.signer
    sign = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise Interleaving::Died, "made-up worker timeout" }
    begin
      il.as(Actor.new(:deploy, grant["grant_id"])) { deploy_worker(world, started) }
    rescue Interleaving::Died
      nil
    end
    signer.define_singleton_method(:sign, sign)
    function = world.functions.functions.fetch(Hosting::Deployer.function_name(app_id))
    function[:versions].fetch("2")[:image_uri] = "#{world.registry.repository_uri(app_id)}@sha256:#{"0badc0de" * 8}"
    world.time += 1000 # the dead worker's hold of the deploy has passed
    { app_id: app_id, wrong: grant, wrong_deploy: started }
  end

  # The repair, paused anywhere, while a new grant's deploy runs and
  # fails its health check, or goes live.
  def test_a_wrong_image_repair_paused_across_a_new_deploy
    [nil, "3"].each do |failing|
      first = ->(world, c, _il) { [Actor.new(:deploy, c[:wrong]["grant_id"]), -> { deploy_worker(world, c[:wrong_deploy]) }] }
      second = lambda do |world, c, il|
        failing_version(world, c[:app_id], failing)
        new_deploy(world, il, World::THIRD_DIGEST)
      end
      assert_holds explore(method(:switched_onto_a_wrong_image), first, second)
    end
  end

  # The new grant's deploy, paused anywhere, while the repair runs.
  def test_a_new_deploy_paused_across_a_wrong_image_repair
    [nil, "3"].each do |failing|
      setup = lambda do |world, il|
        context = switched_onto_a_wrong_image(world, il)
        failing_version(world, context[:app_id], failing)
        grant, started = started_deploy(world, World::THIRD_DIGEST)
        context.merge(h: grant, h_deploy: started)
      end
      first = ->(world, c, _il) { [Actor.new(:deploy, c[:h]["grant_id"]), -> { deploy_worker(world, c[:h_deploy]) }] }
      second = ->(world, c, il) { il.as(Actor.new(:deploy, c[:wrong]["grant_id"])) { deploy_worker(world, c[:wrong_deploy]) } }
      assert_holds explore(setup, first, second)
    end
  end

  # --- the size cap -----------------------------------------------------------

  def guard(world, il)
    world.metrics.database_state = :awake
    il.as(Actor.new(:guard, nil)) { Hosting::Jobs.new(world.deps).database_guard }
  end

  def figures(world, il)
    world.metrics.database_state = :awake
    il.as(Actor.new(:figures, nil)) { Hosting::Jobs.new(world.deps).figures }
  end

  def size!(world, app_id, over)
    world.database.sizes[Hosting::AppDatabase.login(app_id)] = over ? Hosting::AppDatabase::SIZE_LIMIT + 1 : 1
  end

  # A redeploy of an app whose database is over the cap, paused anywhere,
  # while the guard and the figures run; and the guard paused anywhere
  # while the redeploy runs. Whoever comes last, the database is closed.
  def test_a_deploy_and_the_size_cap
    setup = lambda do |world, _il|
      app_id = world.deploy!["app"]["app_id"]
      size!(world, app_id, true)
      grant, started = started_deploy(world, World::OTHER_DIGEST)
      { a: grant, a_deploy: started }
    end
    deploy = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    cap = lambda do |world, _c, il|
      guard(world, il)
      figures(world, il)
    end
    assert_holds explore(setup, deploy, cap)
    the_guard = ->(world, _c, _il) { [Actor.new(:guard, nil), -> { Hosting::Jobs.new(world.deps).database_guard }] }
    redeploy = ->(world, c, il) { il.as(Actor.new(:deploy, c[:a]["grant_id"])) { deploy_worker(world, c[:a_deploy]) } }
    awake = lambda do |world, il|
      world.metrics.database_state = :awake
      setup.call(world, il)
    end
    assert_holds explore(awake, the_guard, redeploy)
  end

  # The figures open a database that is under the cap again, paused
  # anywhere, while it grows over the cap and the guard runs (finding 5
  # of the second review: an opening whose record was never written).
  def test_the_figures_opening_paused_while_the_database_grows_again
    setup = lambda do |world, il|
      app_id = world.deploy!["app"]["app_id"]
      size!(world, app_id, true)
      figures(world, il)
      raise "not closed" unless world.database.roles[Hosting::AppDatabase.login(app_id)][:limit].zero?
      size!(world, app_id, false)
      { app_id: app_id }
    end
    first = ->(world, _c, _il) { [Actor.new(:figures, nil), -> { Hosting::Jobs.new(world.deps).figures }] }
    second = lambda do |world, c, il|
      size!(world, c[:app_id], true)
      guard(world, il)
    end
    assert_holds explore(setup, first, second)
  end

  # --- a deploy and a removal of the whole app --------------------------------

  # The first deploy of an app, paused anywhere, while the app is taken
  # down. Nothing of the app is left, whatever the worker had made, and
  # nothing it sent lands after the app is recorded removed.
  def test_a_deploy_and_a_removal_of_the_whole_app
    setup = lambda do |world, _il|
      grant, started = started_deploy(world, World::DIGEST)
      { a: grant, a_deploy: started }
    end
    first = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    second = lambda do |world, c, il|
      il.removal_asked(c[:a]["app"]["app_id"])
      world.admin_call("POST", "/admin/v1/apps/#{c[:a]["app"]["app_id"]}/take-down", {})
      il.run_teardown_jobs
    end
    found = explore(setup, first, second)
    assert_holds found
  end

  # --- every operation stopped at each of its calls ---------------------------

  # A new grant's deploy must still go live: nothing a stopped operation
  # left may wedge the app.
  def goes_live(world, il, digest)
    grant, started = started_deploy(world, digest)
    il.as(Actor.new(:deploy, grant["grant_id"])) { deploy_worker(world, started) }
    state = world.store.deploy(started["deploy_id"])["state"]
    state == "succeeded" ? [] : ["wedged: a new deploy is #{state}: #{world.store.deploy(started["deploy_id"])["failure"]}"]
  end

  # The first deploy of an app: stopped anywhere, delivered again, and
  # then a new grant's deploy.
  def test_a_first_deploy_stopped_anywhere
    setup = lambda do |world, _il|
      grant, started = started_deploy(world, World::DIGEST)
      { a: grant, a_deploy: started }
    end
    operation = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    recover = lambda do |world, c, il|
      il.as(Actor.new(:deploy, c[:a]["grant_id"])) { il.outcome { deploy_worker(world, c[:a_deploy]) } }
      world.time += 1100
      credential_failure(world) + goes_live(world, il, World::OTHER_DIGEST)
    end
    assert_holds explore_crashes(setup, operation, recover)
  end

  # A redeploy that adds a database to a live app: stopped anywhere,
  # delivered again, then waived. The app has been live, so the Waive
  # drops nothing of it (the invariant "been live"), and its removal is
  # done; a new deploy then goes live on what is there.
  def test_a_redeploy_stopped_anywhere_and_then_waived
    setup = lambda do |world, _il|
      app_id = world.deploy!(manifest: NO_DATABASE)["app"]["app_id"]
      failing_version(world, app_id, "2")
      grant, started = started_deploy(world, World::OTHER_DIGEST)
      { a: grant, a_deploy: started, app_id: app_id }
    end
    operation = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    recover = lambda do |world, c, il|
      il.as(Actor.new(:deploy, c[:a]["grant_id"])) { il.outcome { deploy_worker(world, c[:a_deploy]) } }
      waive(world, c[:a]["grant_id"])
      il.run_teardown_jobs
      il.finish_and_check
      failing_version(world, c[:app_id], nil)
      world.time += 1100
      goes_live(world, il, World::THIRD_DIGEST)
    end
    assert_holds explore_crashes(setup, operation, recover)
  end

  # The same on an app that has never been live, where another grant's
  # deploy made the login: the second deploy is stopped anywhere,
  # delivered again, then waived. Nothing its grant made is left, and
  # the login the other grant made stays.
  def test_a_deploy_of_a_reserved_app_stopped_anywhere_and_then_waived
    setup = lambda do |world, il|
      a_grant, a = started_deploy(world, World::DIGEST)
      app_id = a_grant["app"]["app_id"]
      world.database.fail_on = "CREATE DATABASE"
      il.as(Actor.new(:deploy, a_grant["grant_id"])) { deploy_worker(world, a) }
      world.database.fail_on = nil
      world.time += 1100
      failing_version(world, app_id, "1")
      grant, started = started_deploy(world, World::OTHER_DIGEST)
      { a: grant, a_deploy: started, app_id: app_id }
    end
    operation = ->(world, c, _il) { [Actor.new(:deploy, c[:a]["grant_id"]), -> { deploy_worker(world, c[:a_deploy]) }] }
    recover = lambda do |world, c, il|
      il.as(Actor.new(:deploy, c[:a]["grant_id"])) { il.outcome { deploy_worker(world, c[:a_deploy]) } }
      waive(world, c[:a]["grant_id"])
      il.run_teardown_jobs
      il.finish_and_check
      login = Hosting::AppDatabase.login(c[:app_id])
      left = []
      left << "kept: the waived grant's database is still there" if world.database.databases.key?(login)
      left << "kept: the app is #{world.store.app(c[:app_id])["state"]}" unless world.store.app(c[:app_id])["state"] == "reserved"
      left
    end
    assert_holds explore_crashes(setup, operation, recover)
  end

  # A Waive's removal: stopped anywhere and run again, then a new deploy.
  def test_a_waives_removal_stopped_anywhere
    operation = ->(world, c, _il) { [Actor.new(:waive, c[:g]), removal_of(world, c[:g])] }
    recover = lambda do |world, c, il|
      il.as(Actor.new(:waive, c[:g])) { il.outcome { removal_of(world, c[:g]).call } }
      il.finish_and_check
      goes_live(world, il, World::THIRD_DIGEST)
    end
    assert_holds explore_crashes(method(:waived_failed_deploy), operation, recover)
  end

  # A removal of the whole app: stopped anywhere and run again. Nothing
  # of the app is left on the cluster.
  def test_a_removal_of_the_whole_app_stopped_anywhere
    setup = lambda do |world, il|
      app_id = world.deploy!["app"]["app_id"]
      il.removal_asked(app_id)
      world.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
      world.functions.async.clear
      { app_id: app_id }
    end
    removal = ->(world, c) { -> { Hosting::TeardownWorker.run(world.deps, { "remove_app" => c[:app_id] }) } }
    operation = ->(world, c, _il) { [Actor.new(:removal, nil), removal.call(world, c)] }
    recover = lambda do |world, c, il|
      il.as(Actor.new(:removal, nil)) { il.outcome { removal.call(world, c).call } }
      il.finish_and_check
      left = world.database.databases.keys + world.database.roles.keys
      left.empty? ? [] : ["kept: #{left.join(", ")} after the app was removed"]
    end
    assert_holds explore_crashes(setup, operation, recover)
  end

  # The size cap's close by the guard, and its open by the figures: each
  # stopped anywhere and run again. The database ends closed while over
  # the cap, and open, with its record, once under it.
  def test_the_size_caps_close_and_open_stopped_anywhere
    closing = lambda do |world, _il|
      app_id = world.deploy!["app"]["app_id"]
      world.metrics.database_state = :awake
      world.database.session!(Hosting::AppDatabase.login(app_id))
      size!(world, app_id, true)
      { app_id: app_id }
    end
    the_guard = ->(world, _c, _il) { [Actor.new(:guard, nil), -> { Hosting::Jobs.new(world.deps).database_guard }] }
    closed = lambda do |world, c, il|
      guard(world, il)
      login = Hosting::AppDatabase.login(c[:app_id])
      world.database.roles[login][:limit].zero? && world.store.app(c[:app_id])["database_full"] == true ? [] : ["capped: not closed and recorded"]
    end
    assert_holds explore_crashes(closing, the_guard, closed)

    opening = lambda do |world, il|
      context = closing.call(world, il)
      figures(world, il)
      size!(world, context[:app_id], false)
      context
    end
    the_figures = ->(world, _c, _il) { [Actor.new(:figures, nil), -> { Hosting::Jobs.new(world.deps).figures }] }
    opened = lambda do |world, c, il|
      il.outcome { figures(world, il) }
      login = Hosting::AppDatabase.login(c[:app_id])
      problems = []
      unless world.database.roles[login][:limit] == Hosting::AppDatabase::CONNECTION_LIMIT && world.store.app(c[:app_id])["database_full"] == false
        problems << "capped: not opened and recorded"
      end
      size!(world, c[:app_id], true)
      guard(world, il)
      problems
    end
    assert_holds explore_crashes(opening, the_figures, opened)
    # The figures are not run again: the database grows over the cap
    # first, and the guard must close it whatever was recorded.
    regrown = lambda do |world, c, il|
      login = Hosting::AppDatabase.login(c[:app_id])
      world.database.session!(login) unless world.database.roles[login][:limit].zero?
      size!(world, c[:app_id], true)
      guard(world, il)
      world.database.roles[Hosting::AppDatabase.login(c[:app_id])][:limit].zero? ? [] : ["capped: over the cap and open after the guard"]
    end
    assert_holds explore_crashes(opening, the_figures, regrown)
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
end
