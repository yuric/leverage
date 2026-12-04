require_relative "test_helper"

# A switched deploy found serving a version that runs another image
# (HA-7): what goes back, what is withdrawn, and what a later Waive,
# delivery, sweep or router does with it (HA-11; hosting-api.md, "The
# deploy object").
class WrongImageTest < Minitest::Test
  WRONG_DIGEST = ("0badc0de" * 8).freeze

  def setup
    @w = World.new
  end

  def waive(grant_id)
    @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
            { "action_id" => World::ACTION, "grant_id" => grant_id })
  end

  def share_live_app
    status, = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                      { "action_id" => World::ACTION, "shared" => true })
    assert_equal 200, status
  end

  def started_deploy(digest)
    _, grant = @w.grant(digest: digest)
    @w.registry.push(grant["app"]["app_id"], digest)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    [grant, started]
  end

  # A redeploy whose worker stopped right after its switch (a timeout
  # while signing), so the app is live on it and it has no receipt.
  # Returns its grant and deploy.
  def switched_redeploy(digest = World::OTHER_DIGEST)
    grant, started = started_deploy(digest)
    timeout = Class.new(Exception) # rubocop:disable Lint/InheritException
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise timeout, "made-up worker timeout" }
    assert_raises(timeout) { Hosting::Deployer.new(@w.deps).run(started["deploy_id"]) }
    signer.define_singleton_method(:sign, original)
    assert_equal started["deploy_id"], @w.store.app(grant["app"]["app_id"])["live_deploy_id"]
    [grant, @w.store.deploy(started["deploy_id"])]
  end

  def function(app_id)
    @w.functions.functions.fetch(Hosting::Deployer.function_name(app_id))
  end

  def run_image(app_id, version, digest)
    function(app_id)[:versions].fetch(version)[:image_uri] = "#{@w.registry.repository_uri(app_id)}@sha256:#{digest}"
  end

  def run_deploy(deploy_id)
    Hosting::Deployer.new(@w.deps).run(deploy_id)
  end

  def invoked(app_id)
    name = Hosting::Deployer.function_name(app_id)
    @w.journal.select { |entry| entry[0] == :invoke && entry[1] == name }.map { |entry| entry[2] }
  end

  def visit(app)
    @w.visit("GET", "#{app["name"]}.apps.example", "/", headers: { "accept" => "text/html" })
  end

  def wrong_image_lines
    @w.lines.select { |line| line["event"] == "deploy_wrong_image" }
  end

  # Finding 1: when both the redeploy and the version it replaced run
  # another image, the route is withdrawn. A Waive of that redeploy must
  # still be scoped to it: the first deploy made the database, which
  # stays.
  def test_a_waive_after_a_withdrawal_keeps_the_earlier_deploys_database
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    grant, deploy = switched_redeploy
    run_image(app_id, "1", WRONG_DIGEST)
    run_image(app_id, "2", WRONG_DIGEST)
    run_deploy(deploy["deploy_id"])
    assert_equal "reserved", @w.store.app(app_id)["state"]

    status, body = waive(grant["grant_id"])
    assert_equal "deploy", body["removal"]["scope"], "a Waive of the redeploy is scoped to it (#{status})"
    @w.run_teardown_worker
    assert_includes @w.database.databases.keys, "app_#{app_id}", "the first deploy's database stays"
    refute @w.database.statements.any? { |statement| statement.start_with?("DROP") }
    refute_equal "removed", @w.store.app(app_id)["state"]
  end

  # Finding 2: an earlier version Lambda no longer has is no version to
  # put back: the route is withdrawn, and the alarm's line is logged.
  def test_a_missing_earlier_version_withdraws_the_route
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    run_image(app_id, "2", WRONG_DIGEST)
    function(app_id)[:versions].delete("1")
    run_deploy(deploy["deploy_id"])
    stored = @w.store.deploy(deploy["deploy_id"])
    assert_equal ["failed", "function_failed"], [stored["state"], stored.dig("failure", "code")]
    app = @w.store.app(app_id)
    assert_equal "reserved", app["state"]
    refute app.key?("live_deploy_id")
    @w.journal.clear
    assert_equal 404, visit(app).status
    assert_empty invoked(app_id)
    assert_equal ["withdrawn"], wrong_image_lines.map { |line| line["outcome"] }
  end

  # Finding 2, and the review of #268, finding 1: a restore that meets
  # another transaction (Busy) leaves the route safe all the same: the
  # rejected version was withdrawn in the step that recorded the mismatch,
  # so a visitor at once gets no app and the wrong image is never invoked.
  # The repair is recorded as pending, the alarm's line is logged at once,
  # and the hourly sweep has a worker put the earlier version back.
  def test_a_repair_that_fails_is_retried_by_the_sweep
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    app = @w.store.app(app_id)
    assert_equal 200, visit(app).status, "the router has cached the route to the redeploy"
    run_image(app_id, "2", WRONG_DIGEST)
    store = @w.store
    busy = true
    original = store.method(:restore!)
    store.define_singleton_method(:restore!) do |*args, **options|
      if busy
        busy = false
        raise Hosting::Busy, "made-up transaction conflict"
      end
      original.call(*args, **options)
    end
    run_deploy(deploy["deploy_id"])
    stored = @w.store.deploy(deploy["deploy_id"])
    assert_equal ["failed", "function_failed"], [stored["state"], stored.dig("failure", "code")]
    assert_equal "pending", stored["repair"]
    assert_equal ["pending"], wrong_image_lines.map { |line| line["outcome"] }
    withdrawn = @w.store.app(app_id)
    refute_equal deploy["deploy_id"], withdrawn["live_deploy_id"], "the rejected version no longer owns the app"
    refute_equal "live", @w.store.name(withdrawn["name"])["state"], "nor the route"
    @w.journal.clear
    refute function(app_id)[:versions].key?("2"), "the version is deleted, so a router's cached route to it fails"
    assert_equal 404, visit(withdrawn).status, "a visitor gets no app at once"

    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1"], app.values_at("state", "live_deploy_id", "live_version")
    refute @w.store.deploy(deploy["deploy_id"]).key?("repair"), "no longer pending"
  end

  # Finding 3: a newer grant issued before the switched worker's retry
  # does not stop the retry from checking the version that still serves.
  def test_a_newer_grant_does_not_skip_the_check_of_the_version_that_serves
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    run_image(app_id, "2", WRONG_DIGEST)
    @w.grant(digest: World::THIRD_DIGEST)
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal [first["deploy_id"], "1"], app.values_at("live_deploy_id", "live_version")
    assert_equal ["restored"], wrong_image_lines.map { |line| line["outcome"] }
    # Failed for the image, not as superseded, so the helper reports it.
    assert_equal "function_failed", @w.store.deploy(deploy["deploy_id"]).dig("failure", "code")
  end

  # Finding 4: B is found running another image just after C switched
  # (C records B as what it replaced). B's mismatch is recorded all the
  # same, and a Waive of C never puts B back, even when B's version reads
  # right by then: the route is withdrawn instead.
  def test_a_waive_never_restores_a_version_recorded_as_wrong
    @w.deploy!
    _, b = switched_redeploy
    app_id = b["app_id"]
    run_image(app_id, "2", WRONG_DIGEST)
    world = @w
    start = method(:started_deploy_in)
    c = nil
    functions = @w.functions
    original = functions.method(:image_digest)
    functions.define_singleton_method(:image_digest) do |name, version|
      if version == "2" && c.nil?
        _, c = start.call(world, World::THIRD_DIGEST)
        Hosting::Deployer.new(world.deps).run(c["deploy_id"])
      end
      original.call(name, version)
    end
    run_deploy(b["deploy_id"])
    functions.define_singleton_method(:image_digest, original)
    assert_equal c["deploy_id"], @w.store.app(app_id)["live_deploy_id"], "C went live"
    assert_equal b["deploy_id"], @w.store.deploy(c["deploy_id"])["previous_deploy_id"]
    assert @w.store.deploy(b["deploy_id"])["wrong_image"], "B's mismatch is recorded"
    assert_equal ["changed"], wrong_image_lines.map { |line| line["outcome"] }
    # Suppose B's version reads right by now (or was never deleted).
    function(app_id)[:versions]["2"] ||= Fakes.copy(function(app_id)[:versions].fetch("3"))
    run_image(app_id, "2", World::OTHER_DIGEST)

    waive(@w.store.deploy(c["deploy_id"])["grant_id"])
    @w.run_teardown_worker
    app = @w.store.app(app_id)
    refute_equal b["deploy_id"], app["live_deploy_id"], "B is never put back"
    refute_equal "2", @w.store.name(app["name"])["target"]
  end

  def started_deploy_in(world, digest)
    _, grant = world.grant(digest: digest)
    world.registry.push(grant["app"]["app_id"], digest)
    _, started = world.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    [grant, started]
  end

  # Finding 5: a router that cached the route to the wrong version just
  # before the repair invokes the restored one at once after it.
  def test_a_warm_router_stops_invoking_the_wrong_version_at_once
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    app = @w.store.app(app_id)
    @w.journal.clear
    assert_equal 200, visit(app).status
    assert_equal ["2"], invoked(app_id), "the router cached the route to version 2"
    run_image(app_id, "2", WRONG_DIGEST)
    run_deploy(deploy["deploy_id"])
    refute function(app_id)[:versions].key?("2"), "the rejected version is deleted"
    @w.journal.clear
    assert_equal 200, visit(app).status
    assert_equal "1", invoked(app_id).last, "the same router invokes the restored version"
    refute_includes invoked(app_id).drop(1), "2"
  end

  # The same when the route is withdrawn: the router answers no app.
  def test_a_warm_router_answers_no_app_at_once_after_a_withdrawal
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    app = @w.store.app(app_id)
    assert_equal 200, visit(app).status
    run_image(app_id, "1", WRONG_DIGEST)
    run_image(app_id, "2", WRONG_DIGEST)
    run_deploy(deploy["deploy_id"])
    assert_equal 404, visit(app).status
  end

  # Finding 5 of the review of #295: the rejected version's deletion
  # fails, so the version is still there. A router that cached the route
  # to it before the withdrawal reads a function route again before every
  # call, so it answers no app at once and never invokes the version.
  def test_a_warm_router_honours_a_withdrawal_whose_version_deletion_failed
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    app = @w.store.app(app_id)
    assert_equal 200, visit(app).status
    run_image(app_id, "1", WRONG_DIGEST)
    run_image(app_id, "2", WRONG_DIGEST)
    functions = @w.functions
    functions.define_singleton_method(:delete_version) { |*| raise "made-up deletion failure" }
    run_deploy(deploy["deploy_id"])
    assert function(app_id)[:versions].key?("2"), "the rejected version is still there"
    refute_equal "live", @w.store.name(app["name"])["state"], "its route is withdrawn"
    @w.journal.clear
    assert_equal 404, visit(app).status, "within the router's cache time"
    assert_empty invoked(app_id)
  end

  # Finding 6: once the owner waived A (its grant revoked), a repair of
  # B never puts A back, so A's removal cannot delete a live version.
  def test_a_repair_never_restores_a_waived_version
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    run_image(app_id, "2", WRONG_DIGEST)
    @w.store.revoke_grant(first["grant_id"])
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    refute_equal first["deploy_id"], app["live_deploy_id"]
    assert_equal "reserved", app["state"]
  end

  # Finding 6: a Waive's removal marks the live deploy's replaced version
  # retired only while that deploy is still live; when the app changed
  # after its read, it deletes nothing and tries again later.
  def test_a_waives_removal_deletes_nothing_once_the_app_changed_after_its_read
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    status, = waive(first["grant_id"])
    assert_equal 202, status
    store = @w.store
    kv = @w.kv
    original = store.method(:deploy)
    store.define_singleton_method(:deploy) do |deploy_id|
      read = original.call(deploy_id)
      if deploy_id == second["deploy_id"] && caller_locations.any? { |c| c.path.end_with?("remover.rb") }
        # Another write puts A back after the removal read B as live.
        kv.update(:records, { "pk" => "APP##{app_id}", "sk" => "APP" },
                  set: { "live_deploy_id" => first["deploy_id"], "live_version" => "1", "live_digest" => World::DIGEST })
      end
      read
    end
    begin
      @w.run_teardown_worker
    rescue Hosting::RemovalUnfinished
      nil
    end
    assert function(app_id)[:versions].key?("1"), "the version now live is not deleted"
  end

  # Finding 7: a record from before previous_deploy_id was kept names
  # the version it replaced but not its deploy. The repair finds that
  # deploy and never writes a null live deploy, so a later deploy can
  # still switch.
  def test_a_legacy_record_is_restored_with_its_deploy_found
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    run_image(app_id, "2", WRONG_DIGEST)
    @w.kv.update(:records, { "pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY" }, remove: %w[previous_deploy_id])
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"]], app.values_at("state", "live_deploy_id")
    third = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
  end

  # --- The second review's findings ---------------------------------------

  def database_name(app_id)
    "app_#{app_id}"
  end

  # Second review, finding 1: the first deploy made the database, went
  # live and was withdrawn, so the app is reserved and was never live
  # before it (no live_before). A later grant whose push failed made
  # nothing: its Waive takes nothing of the app's, through the removal
  # worker too.
  def test_a_waive_of_a_later_grant_that_made_nothing_keeps_the_first_deploys_database
    _, first = switched_redeploy(World::DIGEST)
    app_id = first["app_id"]
    run_image(app_id, "1", WRONG_DIGEST)
    run_deploy(first["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal "reserved", app["state"]
    refute app[Hosting::Store::LIVE_BEFORE], "the case live_before does not cover"
    status, later = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal 201, status
    # Its push failed: no deploy started.

    status, body = waive(later["grant_id"])
    assert_equal "deploy", body["removal"]["scope"], "only what the later grant made goes (#{status})"
    @w.run_teardown_worker
    assert_includes @w.database.databases.keys, database_name(app_id), "the first deploy's database stays"
    refute(@w.database.statements.any? { |statement| statement.start_with?("DROP") })
    assert @w.functions.functions.key?(Hosting::Deployer.function_name(app_id)), "its function stays"
    app = @w.store.app(app_id)
    assert_equal ["reserved", true], app.values_at("state", "web_place"), "it keeps its place"
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"]
  end

  # The same, when the other grant's deploy makes the database after the
  # Waive read the app: the whole-app removal's mark is refused, so the
  # Waive chooses again.
  def test_a_whole_app_removal_is_refused_once_another_grant_made_a_resource
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    as_read = @w.store.app(app_id)
    # Another grant's deploy makes the database and function, and fails
    # its health check.
    @w.functions.handlers[Hosting::Deployer.function_name(app_id)] = lambda do |payload, _qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => 500, "headers" => {}, "body" => "no" })
    end
    _, other = started_deploy(World::OTHER_DIGEST)
    assert_equal "health_check_failed", run_deploy(other["deploy_id"]).dig("failure", "code")
    assert_includes @w.database.databases.keys, database_name(app_id)

    assert_raises(Hosting::Remover::Changed) { Hosting::Remover.new(@w.deps).start(as_read, as_read: as_read) }
    refute_equal "removing", @w.store.app(app_id)["state"]
  end

  # Second review, finding 2: a router that cached the route to A before
  # B switched stops invoking A at once when the repair finds both A and
  # B running another image: A is recorded as wrong and its version
  # deleted once no route names it, so the router's read again fires.
  def test_a_router_warmed_on_the_earlier_version_stops_invoking_it_when_both_are_wrong
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    share_live_app
    app = @w.store.app(app_id)
    @w.journal.clear
    assert_equal 200, visit(app).status
    assert_equal ["1"], invoked(app_id), "the router cached the route to version 1"
    _, deploy = switched_redeploy
    run_image(app_id, "1", WRONG_DIGEST)
    run_image(app_id, "2", WRONG_DIGEST)
    run_deploy(deploy["deploy_id"])
    assert_equal "reserved", @w.store.app(app_id)["state"]
    assert @w.store.deploy(first["deploy_id"])[Hosting::Deployer::WRONG_IMAGE], "A is recorded as wrong"
    refute function(app_id)[:versions].key?("1"), "A's version is deleted"
    assert_equal 404, visit(app).status, "the warm router answers no app"
  end

  # Second review, finding 3: a deploy failed by a worker from before the
  # check (neither marker) that still owns the live route is checked by
  # the sweep however old it is.
  def test_the_sweep_checks_an_old_unverified_deploy_that_still_owns_the_route
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    @w.kv.update(:records, { "pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY" },
                 set: { "state" => "failed", "failure" => { "code" => "internal", "message" => "an older worker" },
                        "finished_at" => Hosting::Time3339.format(@w.time) })
    run_image(app_id, "2", WRONG_DIGEST)
    @w.time += 8 * 86_400
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1"], app.values_at("state", "live_deploy_id", "live_version")
  end

  # Second review, finding 4: the sweep hands a switched deploy whose
  # worker may still be running (its claim passed, its step not yet
  # stale) to a teardown worker, which has no receipt keys. That worker
  # only checks the version and the route: it never claims the deploy,
  # signs or fails it.
  def test_the_sweep_never_fails_a_healthy_switched_deploy_for_want_of_receipt_keys
    @w.deploy!
    _, deploy = switched_redeploy
    @w.time += 950 # past the worker's 900 seconds, inside the 960 before it is stale
    Hosting::Jobs.new(@w.deps).sweep
    teardown = @w.deps.dup
    teardown.config = @w.deps.config.dup.tap { |config| config.receipt_keys = [] }
    @w.run_teardown_worker(deps: teardown)
    stored = @w.store.deploy(deploy["deploy_id"])
    refute_equal "failed", stored["state"]
    assert_nil stored["receipt"]
    assert stored[Hosting::Deployer::IMAGE_CHECKED], "its version was checked"
    assert_nil stored["worker"], "never claimed"
  end

  # Second review, finding 5: a switched version Lambda no longer has is
  # repaired as one that runs another image: the verified version before
  # it goes back.
  def test_a_switched_version_lambda_no_longer_has_is_repaired_like_a_wrong_image
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    function(app_id)[:versions].delete("2")
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1"], app.values_at("state", "live_deploy_id", "live_version")
    stored = @w.store.deploy(deploy["deploy_id"])
    assert_equal ["failed", "function_failed"], [stored["state"], stored.dig("failure", "code")]
    refute stored.key?(Hosting::Deployer::REPAIR), "repaired"
    assert_equal ["restored"], wrong_image_lines.map { |line| line["outcome"] }
    @w.journal.clear
    assert_equal 200, visit(app).status
    assert_equal "1", invoked(app_id).last
  end

  # The same with nothing to put back: the route is withdrawn.
  def test_a_first_switched_version_lambda_no_longer_has_withdraws_the_route
    _, deploy = switched_redeploy(World::DIGEST)
    app_id = deploy["app_id"]
    function(app_id)[:versions].delete("1")
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal "reserved", app["state"]
    assert_equal ["withdrawn"], wrong_image_lines.map { |line| line["outcome"] }
  end

  # Second review, finding 6: a record in the historical shape names
  # none of previous_deploy_id, previous_deployed_at and
  # previous_manifest. The restore takes the manifest from the earlier
  # deploy's grant, and leaves the deploy time absent, unknown, rather
  # than make one up.
  def test_a_historical_record_is_restored_with_its_manifest_and_no_made_up_time
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    run_image(app_id, "2", WRONG_DIGEST)
    @w.kv.update(:records, { "pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY" },
                 remove: %w[previous_deploy_id previous_deployed_at previous_manifest])
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1"], app.values_at("state", "live_deploy_id", "live_version")
    assert_equal @w.store.grant(first["grant_id"])["manifest"], app["manifest"], "the manifest is the earlier grant's"
    refute app.key?("deployed_at"), "an unknown time is absent"
    _, body = @w.call("GET", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app")
    assert_equal ["live", nil], body["app"].values_at("state", "deployed_at")
  end

  # Finding 7: when no deploy can be found for it, the route is withdrawn
  # rather than restored with a null live deploy.
  def test_a_legacy_record_whose_deploy_is_unknown_withdraws
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    run_image(app_id, "2", WRONG_DIGEST)
    @w.kv.update(:records, { "pk" => "DEPLOY##{deploy["deploy_id"]}", "sk" => "DEPLOY" }, remove: %w[previous_deploy_id])
    @w.kv.update(:records, { "pk" => "DEPLOY##{first["deploy_id"]}", "sk" => "DEPLOY" }, remove: %w[version])
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal "reserved", app["state"]
    refute app.key?("live_deploy_id"), "never a null"
    third = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
  end

  # --- Review of #285 -----------------------------------------------------

  # Runs block once, after the first statement matching pattern.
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

  MAKER = Hosting::Store::DATABASE_MAKER

  # Finding 2: grant A's deploy failed at its first database statement,
  # having made nothing. Grant B's deploy then makes the database. A
  # Waive of A must not take the whole app and B's database with it: B is
  # their maker. (Every ordering of a Waive and a deploy is
  # DatabaseInterleavingTest's.)
  def test_a_waive_of_a_grant_whose_database_attempt_failed_never_drops_a_later_grants_database
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "CREATE ROLE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    refute_includes @w.database.databases.keys, database_name(app_id), "A made nothing"

    b_grant, b = started_deploy(World::OTHER_DIGEST)
    assert_equal "succeeded", run_deploy(b["deploy_id"])["state"]
    waived = waive(a_grant["grant_id"])
    @w.run_teardown_worker
    assert_equal "deploy", waived[1].dig("removal", "scope"), "A's Waive takes only what A made"
    assert_includes @w.database.databases.keys, database_name(app_id), "B's database stays"
    refute(@w.database.statements.any? { |statement| statement.match?(DeployRemovalTest::DROPPING) })
    app = @w.store.app(app_id)
    refute_includes %w[removing removed], app["state"]
    assert_equal b_grant["grant_id"], app[MAKER], "B made the database"
  end

  # Finding 2: a deploy that stopped after making the database records
  # its grant as their maker before it made them. The next grant's deploy
  # uses what is there and records nothing: what it did not make is never
  # its own, so a Waive of it never drops it.
  def test_a_database_left_by_an_interrupted_deploy_is_used_and_never_adopted
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "REVOKE CONNECT ON DATABASE postgres"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    assert_includes @w.database.databases.keys, database_name(app_id)
    assert_equal a_grant["grant_id"], @w.store.app(app_id)[MAKER]

    _, b = started_deploy(World::OTHER_DIGEST)
    assert_equal "succeeded", run_deploy(b["deploy_id"])["state"]
    assert_equal a_grant["grant_id"], @w.store.app(app_id)[MAKER], "B made nothing"
  end

  # Finding 6: a live web app with no database; a later deploy adds one,
  # fails its health check and is waived. The Waive is scoped to that
  # deploy, and the database and login its grant made go with it, since
  # the version still live does not use them.
  def test_a_waive_removes_the_database_its_own_grant_made_when_nothing_live_uses_it
    no_database = World::WEB_APP.merge("database" => false)
    first = @w.deploy!(manifest: no_database)
    assert_equal "succeeded", first["state"]
    app_id = first["app"]["app_id"]
    refute_includes @w.database.databases.keys, database_name(app_id)
    failing_version(app_id, "2")
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    assert_includes @w.database.databases.keys, database_name(app_id)

    status, body = waive(failed["grant_id"])
    assert_equal "deploy", body["removal"]["scope"], "scoped to the deploy (#{status})"
    @w.run_teardown_worker
    refute_includes @w.database.databases.keys, database_name(app_id), "the database goes"
    refute_includes @w.database.roles.keys, database_name(app_id), "and its login"
    assert_empty @w.database.databases, "nothing is left under the name it was dropped by"
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"]], app.values_at("state", "live_deploy_id")
    assert_nil app[MAKER]
    assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
  end

  # Finding 6: the database the waived grant made stays when the version
  # still live uses it (another grant's deploy reused it and went live).
  def test_a_waive_keeps_its_grants_database_when_the_live_version_uses_it
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    assert_equal first["grant_id"], @w.store.app(app_id)[MAKER]
    failing_version(app_id, "2")
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    waive(failed["grant_id"])
    @w.run_teardown_worker
    assert_includes @w.database.databases.keys, database_name(app_id)
    refute(@w.database.statements.any? { |statement| statement.match?(DeployRemovalTest::DROPPING) })
  end

  # --- Review of #291 -----------------------------------------------------

  # Version `failing` of the app fails its health check; every other passes.
  def failing_version(app_id, failing)
    @w.functions.handlers[Hosting::Deployer.function_name(app_id)] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => qualifier == failing ? 500 : 200, "headers" => {}, "body" => "" })
    end
  end

  def app_key(app_id)
    { "pk" => "APP##{app_id}", "sk" => "APP" }
  end

  # Finding 1: a Waive's drop stopped after it renamed the database for
  # dropping. A later deploy makes the database again and goes live on
  # it. The hourly restart of the Waive's removal finds its grant no
  # longer the newest and drops nothing of the live app's; the database
  # it had already renamed for dropping goes.
  def test_a_resumed_drop_never_takes_a_database_a_later_deploy_went_live_on
    first = @w.deploy!(manifest: World::WEB_APP.merge("database" => false))
    app_id = first["app"]["app_id"]
    failing_version(app_id, "2")
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    waive(failed["grant_id"])
    @w.database.fail_on = "DROP DATABASE"
    assert_raises(RuntimeError) { @w.run_teardown_worker }
    @w.database.fail_on = nil
    assert_equal ["dropping_#{database_name(app_id)}"], @w.database.databases.keys, "renamed, not yet dropped"
    assert_equal failed["grant_id"], @w.store.app(app_id)[MAKER], "the maker stays until the drop is done"

    later = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "succeeded", later["state"]
    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    assert_equal [database_name(app_id)], @w.database.databases.keys, "the live deploy's database stays, the renamed one goes"
    app = @w.store.app(app_id)
    assert_equal ["live", later["deploy_id"]], app.values_at("state", "live_deploy_id")
    assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
    assert(@w.lines.any? { |line| line["event"] == "waived_database_kept" && line["grant_id"] == failed["grant_id"] })
  end

  # Finding 2: a worker whose lease another operation took while it was
  # inside its database step (its time ran out while it paused) runs no
  # further statement and fails its deploy.
  def test_a_worker_that_lost_its_lease_runs_nothing_more
    grant, started = started_deploy(World::DIGEST)
    app_id = grant["app"]["app_id"]
    store = @w.store
    world = @w
    after_statement(/\ACREATE DATABASE/) do
      world.time += Hosting::DatabaseLease::SECONDS + 1
      store.take_database_lease(app_id, "another holder", Hosting::DatabaseLease::SECONDS)
    end
    stored = run_deploy(started["deploy_id"])
    assert_equal ["failed", "database_failed"], [stored["state"], stored.dig("failure", "code")]
    after = @w.database.statements.drop_while { |statement| !statement.start_with?("CREATE DATABASE") }
    assert_equal 1, after.grep_v(/\ASELECT/).length, "nothing after CREATE DATABASE"
    refute_equal "live", @w.store.app(app_id)["state"]
  end

  # Finding 7 of the review of #295: a hard timeout of the deploy worker
  # inside its database step runs no Ruby cleanup, so its hold on the
  # deploy and its database lease stay in storage. Lambda's redelivery
  # while the hold lasts stops as a duplicate; once it has passed, the
  # deploy is past its deadline and fails before any step. A new grant's
  # deploy takes the lease once its time has passed, finds the login
  # there and the database the old worker made never published (it was
  # made sealed under that worker's own name), drops that, makes the
  # database and goes live; a Waive of the old grant drops nothing.
  def test_a_hard_timeout_inside_the_database_step_is_recovered_by_a_new_grant
    grant, started = started_deploy(World::DIGEST)
    app_id = grant["app"]["app_id"]
    deploy_key = { "pk" => "DEPLOY##{started["deploy_id"]}", "sk" => "DEPLOY" }
    kv = @w.kv
    killed = Class.new(Exception) # rubocop:disable Lint/InheritException
    left = nil
    after_statement(/\ACREATE DATABASE/) do
      left = [kv.get(:records, app_key(app_id)), kv.get(:records, deploy_key)]
      raise killed, "made-up hard timeout"
    end
    assert_raises(killed) { run_deploy(started["deploy_id"]) }
    # Lambda ended the process: nothing it would have released is.
    left.each { |item| kv.put(:records, item) }
    assert @w.store.app(app_id)[Hosting::Store::DATABASE_LEASE], "the lease is still held"
    assert @w.store.deploy(started["deploy_id"])["worker_until"], "the hold is still there"

    @w.time += 60
    sent = @w.database.sent.length
    assert_equal "running", run_deploy(started["deploy_id"])["state"], "a duplicate while the hold lasts"
    @w.time += Hosting::Deployer::DEADLINE
    stored = run_deploy(started["deploy_id"])
    assert_equal ["failed", "internal"], [stored["state"], stored.dig("failure", "code")]
    assert_equal sent, @w.database.sent.length, "no redelivery ran a statement"

    later = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", later["state"]
    assert_equal [database_name(app_id)], @w.database.databases.keys
    assert_equal [grant["grant_id"], later["grant_id"]],
                 @w.store.app(app_id).values_at(Hosting::Store::LOGIN_MAKER, MAKER), "each maker is the grant that made it"
    waive(grant["grant_id"])
    @w.run_teardown_worker
    assert_equal [database_name(app_id)], @w.database.databases.keys, "a Waive of the old grant drops nothing"
  end

  # Finding 3: a release before recorded the grant before CREATE ROLE, so
  # a record it left can name a grant whose deploy made nothing. Such a
  # record proves nothing: B's deploy finds nothing there, records itself
  # as the maker (and the old record goes), and a Waive of A takes only
  # what A made, which is nothing.
  def test_a_legacy_ownership_record_proves_nothing
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "CREATE ROLE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    # As that release left it: the grant recorded, nothing made.
    @w.kv.update(:records, app_key(app_id), set: { "database_grant_id" => a_grant["grant_id"] }, remove: [MAKER])

    b_grant, b = started_deploy(World::OTHER_DIGEST)
    assert_equal "succeeded", run_deploy(b["deploy_id"])["state"]
    app = @w.store.app(app_id)
    assert_equal b_grant["grant_id"], app[MAKER]
    refute app.key?("database_grant_id"), "the old record named nothing that was there"
    waived = waive(a_grant["grant_id"])
    @w.run_teardown_worker
    assert_equal "deploy", waived[1].dig("removal", "scope"), "A's Waive takes only what A made"
    assert_includes @w.database.databases.keys, database_name(app_id), "B's database stays"
    refute(@w.database.statements.any? { |statement| statement.match?(DeployRemovalTest::DROPPING) })
  end

  # Finding 3: an old record whose database is there is not adopted: the
  # deploy that finds it uses it and records nothing, and the old record
  # stays, proving nothing.
  def test_a_legacy_ownership_record_whose_database_is_there_is_not_adopted
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "REVOKE CONNECT ON DATABASE postgres"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    @w.kv.update(:records, app_key(app_id), set: { "database_grant_id" => a_grant["grant_id"] }, remove: [MAKER])
    _, b = started_deploy(World::OTHER_DIGEST)
    assert_equal "succeeded", run_deploy(b["deploy_id"])["state"]
    assert_equal [nil, a_grant["grant_id"]], @w.store.app(app_id).values_at(MAKER, "database_grant_id")
  end

  # Finding 5: on a live app with no database, a redeploy makes the login
  # and the database and fails before it finishes hardening them, or
  # before it published the database it made. A Waive of it drops what
  # its grant made, recorded before it made it, since nothing else uses
  # it, before its removal is done.
  def test_a_waive_drops_what_its_grants_unfinished_making_made
    ["REVOKE CONNECT ON DATABASE postgres", "REVOKE ALL ON DATABASE making_"].each do |failing|
      @w = World.new
      first = @w.deploy!(manifest: World::WEB_APP.merge("database" => false))
      app_id = first["app"]["app_id"]
      @w.database.fail_on = failing
      failed = @w.deploy!(digest: World::OTHER_DIGEST)
      @w.database.fail_on = nil
      assert_equal "database_failed", failed.dig("failure", "code")
      refute_empty @w.database.databases

      status, body = waive(failed["grant_id"])
      assert_equal "deploy", body["removal"]["scope"], "scoped to the deploy (#{status})"
      @w.run_teardown_worker
      assert_empty @w.database.databases, "the database goes, published or not (#{failing})"
      refute_includes @w.database.roles.keys, database_name(app_id), "and its login"
      app = @w.store.app(app_id)
      assert_equal ["live", first["deploy_id"]], app.values_at("state", "live_deploy_id")
      refute app.key?(MAKER)
      refute app.key?(Hosting::Store::LOGIN_MAKER)
      assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
    end
  end

  # The first `times` withdrawals meet another transaction.
  def busy_withdrawals(times)
    store = @w.store
    original = store.method(:withdraw_route!)
    left = times
    store.define_singleton_method(:withdraw_route!) do |*args, **options|
      if left.positive?
        left -= 1
        raise Hosting::Busy, "made-up transaction conflict"
      end
      original.call(*args, **options)
    end
  end

  # Finding 4: the withdrawal written with the mismatch meets another
  # transaction, and so does the next. It is tried again while the deploy
  # is still live, so the wrong image stops serving in this run.
  def test_a_second_withdrawal_conflict_is_tried_again_while_the_deploy_is_live
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    run_image(app_id, "2", WRONG_DIGEST)
    busy_withdrawals(2)
    run_deploy(deploy["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1"], app.values_at("state", "live_deploy_id", "live_version")
    assert_equal ["restored"], wrong_image_lines.map { |line| line["outcome"] }
  end

  # Finding 4: a withdrawal that keeps meeting conflicts is tried a
  # bounded number of times; the deploy is left with its repair pending,
  # which the hourly sweep finishes.
  def test_a_withdrawal_that_keeps_meeting_conflicts_is_left_to_the_sweep
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    run_image(app_id, "2", WRONG_DIGEST)
    busy_withdrawals(1_000)
    run_deploy(deploy["deploy_id"])
    stored = @w.store.deploy(deploy["deploy_id"])
    assert_equal [true, "pending"], stored.values_at(Hosting::Deployer::WRONG_IMAGE, Hosting::Deployer::REPAIR)
    @w.store.singleton_class.remove_method(:withdraw_route!)
    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1"], app.values_at("state", "live_deploy_id", "live_version")
    refute @w.store.deploy(deploy["deploy_id"]).key?(Hosting::Deployer::REPAIR)
  end

  # Finding 4: the withdrawal lands and the deletion of the rejected
  # version then fails. The repair stays pending, the route stays off the
  # version, and the hourly sweep deletes it and puts the earlier version
  # back.
  def test_a_failed_deletion_after_the_withdrawal_is_left_to_the_sweep
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
    share_live_app
    run_image(app_id, "2", WRONG_DIGEST)
    functions = @w.functions
    original = functions.method(:delete_version)
    failures = 1
    functions.define_singleton_method(:delete_version) do |name, version|
      if version == "2" && failures.positive?
        failures -= 1
        raise "made-up Lambda failure"
      end
      original.call(name, version)
    end
    run_deploy(deploy["deploy_id"])
    stored = @w.store.deploy(deploy["deploy_id"])
    assert_equal [true, "pending"], stored.values_at(Hosting::Deployer::WRONG_IMAGE, Hosting::Deployer::REPAIR)
    app = @w.store.app(app_id)
    refute_equal deploy["deploy_id"], app["live_deploy_id"]
    refute_equal "live", @w.store.name(app["name"])["state"], "the route is off the version"
    assert function(app_id)[:versions].key?("2"), "the deletion failed"

    @w.time += 3600
    Hosting::Jobs.new(@w.deps).sweep
    @w.run_teardown_worker
    refute function(app_id)[:versions].key?("2"), "the sweep deletes it"
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1"], app.values_at("state", "live_deploy_id", "live_version")
    refute @w.store.deploy(deploy["deploy_id"]).key?(Hosting::Deployer::REPAIR)
  end
end
