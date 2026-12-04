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
      if !fired && sql.match?(pattern)
        fired = true
        block.call
      end
      result
    end
  end

  # Finding 2: grant A's deploy is recorded as making the database, and
  # its first database statement fails. Grant B's deploy then makes the
  # database. A delayed Waive of A, arriving before B's deploy makes the
  # function, must not take the whole app and B's database with it: A's
  # attempt was never confirmed, and B's deploy reconciled it.
  def test_a_waive_of_a_grant_whose_database_attempt_failed_never_drops_a_later_grants_database
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "CREATE ROLE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    refute_includes @w.database.databases.keys, database_name(app_id), "A made nothing"

    _, b = started_deploy(World::OTHER_DIGEST)
    waived = nil
    after_statement(/\ACREATE DATABASE/) do
      waived = waive(a_grant["grant_id"])
      @w.run_teardown_worker
    end
    run_deploy(b["deploy_id"])
    refute_nil waived
    assert_equal "deploy", waived[1].dig("removal", "scope"), "A's Waive takes only what A made"
    assert_includes @w.database.databases.keys, database_name(app_id), "B's database stays"
    refute(@w.database.statements.any? { |statement| statement.start_with?("DROP") })
    app = @w.store.app(app_id)
    refute_includes %w[removing removed], app["state"]
    assert_equal b["grant_id"], app[Hosting::Store::RESOURCE_GRANTS[:database]], "B owns the database it made"
  end

  # Finding 2: an attempt whose deploy stopped after making the database
  # (its confirmation never written) is adopted by the next grant's
  # deploy, which then owns it.
  def test_an_interrupted_database_attempt_that_made_the_database_is_adopted
    a_grant, a = started_deploy(World::DIGEST)
    app_id = a_grant["app"]["app_id"]
    @w.database.fail_on = "REVOKE ALL ON DATABASE"
    assert_equal "failed", run_deploy(a["deploy_id"])["state"]
    @w.database.fail_on = nil
    assert_includes @w.database.databases.keys, database_name(app_id)
    refute_equal a_grant["grant_id"], @w.store.app(app_id)[Hosting::Store::RESOURCE_GRANTS[:database]],
                 "an attempt that failed is not confirmed ownership"

    _, b = started_deploy(World::OTHER_DIGEST)
    assert_equal "succeeded", run_deploy(b["deploy_id"])["state"]
    assert_equal b["grant_id"], @w.store.app(app_id)[Hosting::Store::RESOURCE_GRANTS[:database]]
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
    @w.functions.handlers[Hosting::Deployer.function_name(app_id)] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => qualifier == "2" ? 500 : 200, "headers" => {}, "body" => "" })
    end
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    assert_includes @w.database.databases.keys, database_name(app_id)

    status, body = waive(failed["grant_id"])
    assert_equal "deploy", body["removal"]["scope"], "scoped to the deploy (#{status})"
    @w.run_teardown_worker
    refute_includes @w.database.databases.keys, database_name(app_id), "the database goes"
    refute_includes @w.database.roles.keys, database_name(app_id), "and its login"
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"]], app.values_at("state", "live_deploy_id")
    assert_nil app[Hosting::Store::RESOURCE_GRANTS[:database]]
    assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
  end

  # Finding 6: the database the waived grant made stays when the version
  # still live uses it (another grant's deploy reused it and went live).
  def test_a_waive_keeps_its_grants_database_when_the_live_version_uses_it
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    first_grant = first["grant_id"]
    assert_equal first_grant, @w.store.app(app_id)[Hosting::Store::RESOURCE_GRANTS[:database]]
    @w.functions.handlers[Hosting::Deployer.function_name(app_id)] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => qualifier == "2" ? 500 : 200, "headers" => {}, "body" => "" })
    end
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "health_check_failed", failed.dig("failure", "code")
    waive(failed["grant_id"])
    @w.run_teardown_worker
    assert_includes @w.database.databases.keys, database_name(app_id)
    refute(@w.database.statements.any? { |statement| statement.start_with?("DROP") })
  end
end
