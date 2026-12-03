require_relative "test_helper"

# The races the last review of the hosting lifecycle left (its findings 5,
# 6 and 7), and the tracker's follow-ups: an hourly edge repair that read
# the name table before a retirement, a Waive that ends while a redeploy is
# still making its version or files, a switch that reaches its deadline in
# its own reads, and a Waive whose grant aged out (HA-11, HA-24;
# hosting-api.md, "Remove app" and "The edge").
class LifecycleRacesTest < Minitest::Test
  STATIC = { "stack" => "static_site" }.freeze

  def setup
    @w = World.new
  end

  def app_path(suffix = "")
    "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app#{suffix}"
  end

  def waive(grant_id)
    @w.call("POST", app_path("/remove"), { "action_id" => World::ACTION, "grant_id" => grant_id })
  end

  def share
    @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => true })
  end

  def started_deploy(digest:, files: {})
    _, grant = @w.grant(digest: digest, manifest: files.empty? ? World::WEB_APP : STATIC)
    @w.registry.push(grant["app"]["app_id"], digest, files: files)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    [grant, started]
  end

  def files_under(prefix)
    @w.sites.objects.keys.grep(/\A#{Regexp.escape(prefix)}/)
  end

  # --- Review finding 5: the hourly repair and a retirement ---------------

  # The hourly repair reads the name table (B), and before it looks at the
  # edge a Waive puts A back, publishes A and deletes B's files after its
  # two looks. The repair must not publish B, whose files are gone: it
  # reads the entry again before it publishes.
  def test_a_reconcile_paused_across_a_retirement_never_publishes_the_retired_files
    first = @w.deploy!(manifest: STATIC)
    app_id = first["app"]["app_id"]
    name = first["app"]["name"]
    share
    restore = failing_receipts
    second = @w.deploy!(manifest: STATIC, digest: World::OTHER_DIGEST)
    restore.call
    earlier = "sites/#{app_id}/#{first["deploy_id"]}/"
    retired = "sites/#{app_id}/#{second["deploy_id"]}/"
    assert_equal({ name => retired }, @w.edge.entries)

    kv = @w.kv
    world = @w
    original_scan = kv.method(:scan)
    paused = false
    kv.define_singleton_method(:scan) do |table|
      snapshot = original_scan.call(table)
      if table == :names && !paused
        paused = true
        world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                   { "action_id" => World::ACTION, "grant_id" => second["grant_id"] })
        world.run_teardown_worker
      end
      snapshot
    end
    @w.store.reconcile_edge
    assert paused
    assert_empty files_under(retired), "the Waive deleted the files it retired"
    assert_equal({ name => earlier }, @w.edge.entries)
    deleted = @w.journal.index([:delete_prefix, retired])
    refute_nil deleted
    refute_includes @w.journal[deleted..], [:edge_put, name, retired], "the repair published files that are gone"
  end

  # A publication claims the name entry before it writes the edge, only
  # while the entry still names that prefix; a retirement counts no look
  # while a claim may still land. So a publish that read the old prefix
  # and is held up after its claim cannot land after the files went.
  def test_a_retirement_counts_no_look_while_a_publication_of_the_prefix_may_land
    first = @w.deploy!(manifest: STATIC)
    app_id = first["app"]["app_id"]
    name = first["app"]["name"]
    share
    earlier = "sites/#{app_id}/#{first["deploy_id"]}/"
    assert @w.store.claim_edge_publish(name, earlier), "the entry names the prefix: the claim is taken"
    claimed_until = @w.store.name(name)[Hosting::EdgeSites::CLAIM]
    assert_operator claimed_until, :>, @w.time.to_i
    @w.deploy!(manifest: STATIC, digest: World::OTHER_DIGEST)
    refute @w.store.claim_edge_publish(name, earlier), "no claim of a prefix the entry no longer names"

    deleted_at = nil
    sites = @w.sites
    world = @w
    original_delete = sites.method(:delete_prefix)
    sites.define_singleton_method(:delete_prefix) do |prefix|
      deleted_at = world.time.to_i if prefix == earlier
      original_delete.call(prefix)
    end
    assert Hosting::EdgeSites.delete_retired(@w.deps, name, earlier)
    assert deleted_at
    assert_operator deleted_at, :>=, claimed_until + Hosting::EdgeSites::SETTLE,
                    "both counted looks came after the claim had run out"
    assert_empty files_under(earlier)
  end

  # --- Review finding 6: a Waive and a redeploy still making things -------

  # The Waive lands while the redeploy's worker is publishing its version.
  # The removal waits for that publication to end, then deletes the version
  # it recorded, so nothing is left that only the app's removal collects.
  def test_a_waive_waits_for_the_version_a_running_redeploy_is_publishing
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    grant, started = started_deploy(digest: World::OTHER_DIGEST)
    functions = @w.functions
    world = @w
    original_publish = functions.method(:publish)
    unfinished = nil
    functions.define_singleton_method(:publish) do |config|
      unless unfinished
        unfinished = false
        world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                   { "action_id" => World::ACTION, "grant_id" => grant["grant_id"] })
        begin
          world.run_teardown_worker
        rescue Hosting::RemovalUnfinished
          unfinished = true
        end
      end
      original_publish.call(config)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert unfinished, "the removal did not end while the version was being published"
    refute_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "2"], [deploy["state"], deploy["version"]]

    Hosting::Remover.new(@w.deps).run_deploy_removal(grant["grant_id"])
    assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    refute @w.functions.functions["app-#{app_id}"][:versions].key?("2"), "the waived version goes"
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("1")
    assert_equal [first["deploy_id"], "1"], @w.store.app(app_id).values_at("live_deploy_id", "live_version")
  end

  # D119: a static redeploy whose unpacker never answered has no
  # site_prefix, but the unpacker may have written files under the
  # deploy's own prefix. The Waive waits for the unpacker's record to end
  # and deletes them.
  def test_a_waive_deletes_the_files_of_a_static_redeploy_whose_unpacker_never_answered
    first = @w.deploy!(manifest: STATIC)
    app_id = first["app"]["app_id"]
    grant, started = started_deploy(digest: World::OTHER_DIGEST, files: { "index.html" => "<h1>new</h1>" })
    handler = @w.functions.handlers["leverage-hosting-site-unpack"]
    @w.functions.handlers["leverage-hosting-site-unpack"] = lambda do |payload, qualifier, timeout|
      handler.call(payload, qualifier, timeout) # it wrote the files
      raise Hosting::InvokeTimeout, "made-up lost answer"
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "function_failed", nil], [deploy["state"], deploy.dig("failure", "code"), deploy["site_prefix"]]
    left = "sites/#{app_id}/#{started["deploy_id"]}/"
    refute_empty files_under(left)

    assert_equal 202, waive(grant["grant_id"]).first
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    assert_empty files_under(left), "the unpacker's files go"
    refute_empty files_under("sites/#{app_id}/#{first["deploy_id"]}/"), "the live files stay"
  end

  # D118: a redeploy of a live app that failed before its switch is not
  # what answers; waiving it takes only its own, never the app or its
  # database.
  def test_waiving_a_failed_redeploy_of_a_live_app_keeps_the_app_and_its_database
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => qualifier == "2" ? 500 : 200, "body" => "" })
    end
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal %w[failed health_check_failed], [failed["state"], failed.dig("failure", "code")]
    status, body = waive(failed["grant_id"])
    assert_equal [202, "deploy"], [status, body["removal"]["scope"]]
    @w.run_teardown_worker
    status, body = waive(failed["grant_id"])
    assert_equal [200, "deploy", "done", "live"], [status, body["removal"]["scope"], body["removal"]["state"], body["app"]["state"]]
    assert_equal [first["deploy_id"], "1"], @w.store.app(app_id).values_at("live_deploy_id", "live_version")
    assert_includes @w.database.databases.keys, "app_#{app_id}"
    refute @w.database.statements.any? { |statement| statement.start_with?("DROP") }
    refute @w.functions.functions["app-#{app_id}"][:versions].key?("2")
  end

  # --- Review finding 7: the switch and the deadline ----------------------

  # A worker that enters the switch a second before the deadline and spends
  # longer than that on its reads does not switch: the deadline is checked
  # again just before the transaction, and the app stays on the earlier
  # version.
  def test_a_switch_whose_reads_reach_the_deadline_does_not_switch
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    deadline = Time.iso8601(started["started_at"]) + Hosting::Deployer::DEADLINE
    world = @w
    store = @w.store
    original_switch = store.method(:switch!)
    store.define_singleton_method(:switch!) do |*args, **options|
      world.time = deadline - 1
      kv = world.kv
      original_get = kv.method(:get)
      kv.define_singleton_method(:get) do |table, key|
        world.time += 5 if table == :names # a slow read
        original_get.call(table, key)
      end
      begin
        original_switch.call(*args, **options)
      ensure
        kv.define_singleton_method(:get, original_get)
      end
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "internal", nil], [deploy["state"], deploy.dig("failure", "code"), deploy["switched"]]
    assert_equal [first["deploy_id"], "1"], @w.store.app(app_id).values_at("live_deploy_id", "live_version")
    assert_equal "1", @w.store.name(first["app"]["name"])["target"]
  end

  # The switch's transaction waits no longer than the time left before the
  # deadline.
  def test_the_switch_transaction_is_bounded_by_the_time_left
    _, started = started_deploy(digest: World::DIGEST)
    deadline = Time.iso8601(started["started_at"]) + Hosting::Deployer::DEADLINE
    kv = @w.kv
    world = @w
    timeouts = []
    original = kv.method(:write_all)
    kv.define_singleton_method(:write_all) do |writes, timeout: nil|
      timeouts << [timeout, deadline - world.time] if writes.first[:update] == :names
      original.call(writes, timeout: timeout)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal "succeeded", @w.store.deploy(started["deploy_id"])["state"]
    timeout, left = timeouts.sole
    refute_nil timeout, "the switch names a timeout"
    assert_operator timeout, :<=, left
    assert_operator timeout, :>, 0
  end

  # --- D121: a Waive whose grant aged out ---------------------------------

  # A grant that started a deploy keeps no expiry: the Waive of that
  # deploy finds it however long after. A grant the app does not know is
  # refused with its own code, not as an app that is not there.
  def test_a_started_grant_is_kept_and_an_unknown_grant_has_its_own_refusal
    deploy = @w.deploy!
    grant = @w.store.grant(deploy["grant_id"])
    assert_nil grant["ttl"], "a grant with a deploy does not expire"
    _, unstarted = @w.grant(digest: World::OTHER_DIGEST)
    refute_nil @w.store.grant(unstarted["grant_id"])["ttl"], "a grant that started nothing still expires"
    status, body = waive("grant_#{"a" * 26}")
    assert_equal [404, "grant_not_found"], [status, body.dig("error", "code")]
    status, body = @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/00000000-0000-4000-8000-000000000999/app/remove",
                           { "action_id" => World::ACTION, "grant_id" => deploy["grant_id"] })
    assert_equal [404, "not_found"], [status, body.dig("error", "code")]
  end

  # --- D111, D114: a site unpacker that did not answer --------------------

  def test_a_throttled_or_unanswered_site_unpacker_is_logged
    { Hosting::InvokeThrottled => "throttled", Hosting::InvokeTimeout => "no_answer" }.each do |error, reason|
      world = World.new
      _, grant = world.grant(manifest: STATIC)
      world.registry.push(grant["app"]["app_id"], World::DIGEST, files: { "index.html" => "<h1>hi</h1>" })
      _, started = world.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
      world.functions.handlers["leverage-hosting-site-unpack"] = ->(*) { raise error, "made-up" }
      Hosting::Deployer.new(world.deps).run(started["deploy_id"])
      assert_equal "function_failed", world.store.deploy(started["deploy_id"]).dig("failure", "code")
      line = world.lines.find { |logged| logged["event"] == "site_unpack_failed" }
      refute_nil line, error.name
      assert_equal [started["deploy_id"], reason], line.values_at("deploy_id", "reason")
    end
  end

  private

  def failing_receipts
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    -> { signer.define_singleton_method(:sign, original) }
  end
end
