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

  # Finding 2: a repair that meets another transaction (Busy) is recorded
  # as pending, the alarm's line is logged at once, and the hourly sweep
  # has a worker try it again until the route is safe.
  def test_a_repair_that_fails_is_retried_by_the_sweep
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, deploy = switched_redeploy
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
    assert_equal deploy["deploy_id"], @w.store.app(app_id)["live_deploy_id"], "not yet repaired"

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
end
