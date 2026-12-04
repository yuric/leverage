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
    kv.define_singleton_method(:scan) do |table, **options|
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

  # --- Review of #265 ------------------------------------------------------

  # Finding 6: the grant's binding and the deploy are one write. A start
  # whose answer was lost after that write is asked again and answers the
  # deploy, which exists, and its worker is asked again.
  def test_a_start_whose_bind_answer_was_lost_answers_the_deploy_when_asked_again
    _, grant = @w.grant
    @w.registry.push(grant["app"]["app_id"], World::DIGEST)
    kv = @w.kv
    lost = false
    original_put = kv.method(:put)
    original_all = kv.method(:write_all)
    kv.define_singleton_method(:put) do |table, item, **options|
      if item["sk"] == "DEPLOY" && !lost
        lost = true
        raise "made-up lost answer"
      end
      original_put.call(table, item, **options)
    end
    kv.define_singleton_method(:write_all) do |writes, **options|
      original_all.call(writes, **options)
      if !lost && writes.any? { |write| write[:item].to_h["sk"] == "DEPLOY" }
        lost = true
        raise "made-up lost answer"
      end
      nil
    end
    start = -> { @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST }) }
    assert_equal 500, start.call.first
    assert lost
    kv.define_singleton_method(:put, original_put)
    kv.define_singleton_method(:write_all, original_all)
    status, deploy = start.call
    assert_equal [200, "queued"], [status, deploy["state"]]
    refute_nil @w.store.deploy(deploy["deploy_id"])
    assert(@w.functions.async.any? { |name, payload| name == "leverage-hosting-deploy" && payload["deploy_id"] == deploy["deploy_id"] },
           "the worker is asked again")
  end

  # Finding 5: a grant keeps no expiry from its issue: a first push that
  # failed leaves a grant a Waive still finds, which then removes the app
  # and gives its place back.
  def test_a_grant_whose_push_failed_is_still_waivable
    _, grant = @w.grant
    assert_nil @w.store.grant(grant["grant_id"])["ttl"]
    status, body = waive(grant["grant_id"])
    assert_equal [202, "app"], [status, body["removal"]["scope"]]
  end

  # Finding 3: a Waive that lands just before the deploy worker records its
  # unpack: the record is refused, so no unpacker starts after the
  # removal read the records, and no files are left.
  def test_no_unpack_begins_after_a_waive_of_its_deploy
    @w.deploy!(manifest: STATIC)
    grant, started = started_deploy(digest: World::OTHER_DIGEST, files: { "index.html" => "<h1>new</h1>" })
    store = @w.store
    world = @w
    original = store.method(:begin_unpack)
    waived = false
    # The image's deletion has not taken effect when the unpacker reads it.
    @w.registry.define_singleton_method(:delete_image) { |*| nil }
    store.define_singleton_method(:begin_unpack) do |*arguments, **options|
      unless waived
        waived = true
        world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                   { "action_id" => World::ACTION, "grant_id" => grant["grant_id"] })
        world.run_teardown_worker
      end
      original.call(*arguments, **options)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert waived
    assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    assert_equal "superseded", @w.store.deploy(started["deploy_id"]).dig("failure", "code")
    assert_empty files_under("sites/#{started["app"]["app_id"]}/#{started["deploy_id"]}/")
  end

  # Finding 7: a switch whose transaction was written but whose answer was
  # lost is read back: the deploy goes on to its receipt rather than fail
  # while it is what answers.
  def test_a_switch_whose_answer_was_lost_is_read_back
    @w.deploy!
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    kv = @w.kv
    original = kv.method(:write_all)
    lost = false
    kv.define_singleton_method(:write_all) do |writes, **options|
      original.call(writes, **options)
      if !lost && writes.any? { |write| write.dig(:set, "switched") }
        lost = true
        raise "made-up lost answer"
      end
      nil
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert lost
    assert_equal "succeeded", @w.store.deploy(started["deploy_id"])["state"]
    assert_equal started["deploy_id"], @w.store.app(started["app"]["app_id"])["live_deploy_id"]
  end

  # Finding 4: a second delivery of the deploy worker never shares the
  # first one's publication, and a Waive collects what the first one
  # publishes.
  def test_a_second_worker_does_not_share_a_publication
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    grant, started = started_deploy(digest: World::OTHER_DIGEST)
    functions = @w.functions
    world = @w
    original = functions.method(:publish)
    held = false
    functions.define_singleton_method(:publish) do |config|
      unless held
        held = true
        Hosting::Deployer.new(world.deps).run(started["deploy_id"]) # the second delivery
        world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                   { "action_id" => World::ACTION, "grant_id" => grant["grant_id"] })
        begin
          world.run_teardown_worker
        rescue Hosting::RemovalUnfinished
          nil
        end
      end
      original.call(config)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    Hosting::Remover.new(@w.deps).run_deploy_removal(grant["grant_id"])
    assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    assert_equal ["1"], @w.functions.functions["app-#{app_id}"][:versions].keys
  end

  # Finding 4, and finding 3 of the second review: a publication whose
  # answer was lost made a version no record names, and Lambda lists it
  # only after the removal's first look. The publication's mark is kept,
  # so the removal looks again once it has passed, and finds the version
  # by its deploy.
  def test_a_waive_finds_a_version_whose_publication_answer_was_lost
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    grant, started = started_deploy(digest: World::OTHER_DIGEST)
    functions = @w.functions
    original = functions.method(:publish)
    functions.define_singleton_method(:publish) do |config|
      original.call(config)
      raise "made-up lost answer"
    end
    listed = functions.method(:versions_described)
    looks = 0
    functions.define_singleton_method(:versions_described) do |name, description|
      looks += 1
      looks == 1 ? [] : listed.call(name, description)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    functions.define_singleton_method(:publish, original)
    assert_equal "function_failed", @w.store.deploy(started["deploy_id"]).dig("failure", "code")
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("2")
    waive(grant["grant_id"])
    2.times do
      @w.run_teardown_worker
    rescue Hosting::RemovalUnfinished
      nil
    end
    Hosting::Remover.new(@w.deps).run_deploy_removal(grant["grant_id"])
    assert_operator looks, :>=, 2
    assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    assert_equal ["1"], @w.functions.functions["app-#{app_id}"][:versions].keys
  end

  # Finding 1: Share off that completes while a repair's write is in
  # flight wins: the write fails on the edge's changed version and checks
  # the entry again, so nothing is published after the withdrawal, even if
  # the writer stopped before it read the entry back.
  def test_a_withdrawal_wins_over_a_write_in_flight
    first = @w.deploy!(manifest: STATIC)
    name = first["app"]["name"]
    share
    world = @w
    @w.edge.before_write = lambda do
      world.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                 { "action_id" => World::ACTION, "shared" => false })
    end
    @w.journal.clear
    @w.store.resync_edge(name, held: true)
    withdrawn = @w.journal.index([:edge_delete, name])
    refute_nil withdrawn
    refute_includes @w.journal[withdrawn..], [:edge_put, name, "sites/#{first["app"]["app_id"]}/#{first["deploy_id"]}/"],
                    "a write landed after the withdrawal"
    assert_empty @w.edge.entries
  end

  # Finding 2: a writer that passed its check, then stalled while a Waive
  # put the earlier files back and deleted the retired ones, resumes; its
  # write must not land.
  def test_a_stalled_writer_never_publishes_retired_files
    first = @w.deploy!(manifest: STATIC)
    app_id = first["app"]["app_id"]
    name = first["app"]["name"]
    share
    restore = failing_receipts
    second = @w.deploy!(manifest: STATIC, digest: World::OTHER_DIGEST)
    restore.call
    retired = "sites/#{app_id}/#{second["deploy_id"]}/"
    world = @w
    @w.edge.before_write = lambda do
      world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                 { "action_id" => World::ACTION, "grant_id" => second["grant_id"] })
      world.run_teardown_worker
    end
    @w.journal.clear
    @w.store.resync_edge(name, held: true)
    assert_empty files_under(retired)
    deleted = @w.journal.index([:delete_prefix, retired])
    refute_nil deleted
    refute_includes @w.journal[deleted..], [:edge_put, name, retired], "the stalled write landed after the files went"
    assert_equal({ name => "sites/#{app_id}/#{first["deploy_id"]}/" }, @w.edge.entries)
  end

  # Finding 8: a repair whose write failed is not counted as published,
  # and the hourly job reports the failure for its alarm.
  def test_a_failed_repair_reaches_the_hourly_job
    @w.deploy!(manifest: STATIC)
    share
    @w.edge.entries.clear
    @w.edge.define_singleton_method(:put) { |*, **| raise "made-up key value store failure" }
    Hosting::Jobs.new(@w.deps).send(:reconcile_edge)
    assert(@w.lines.any? { |line| line["event"] == "edge_reconcile_failed" })
    refute(@w.lines.any? { |line| line["event"] == "edge_reconciled" && line["published"].to_i.positive? })
  end

  # --- Second review of #265 ---------------------------------------------

  # Finding 1: Share off of a name that is not at the edge, while a write
  # of it is past its fence. The write lands between the delete (which
  # changes nothing, the name being absent) and the rest of the
  # withdrawal; the ETag must already have changed, so it fails.
  def test_a_write_between_share_offs_steps_never_leaves_the_site_public
    first = @w.deploy!(manifest: STATIC)
    name = first["app"]["name"]
    share
    prefix = @w.edge.entries.fetch(name)
    @w.edge.entries.clear # the share's own publish never landed
    edge = @w.edge
    seen = edge.etag # read by a write that then passed its fence
    original = edge.method(:delete)
    tried = false
    edge.define_singleton_method(:delete) do |key|
      result = original.call(key)
      unless tried
        tried = true
        land(name, prefix, seen)
      end
      result
    end
    @w.call("PUT", app_path("/share"), { "action_id" => World::ACTION, "shared" => false })
    assert tried
    assert_empty @w.edge.entries, "the site stayed public after Share off"
  end

  # Finding 4: a second delivery of the deploy worker while the first is
  # still running stops before any side effect, and the deploy keeps the
  # deploy before it as its predecessor, so a Waive puts that one back.
  def test_a_second_delivery_stops_before_any_side_effect
    first = @w.deploy!
    grant, started = started_deploy(digest: World::OTHER_DIGEST)
    store = @w.store
    world = @w
    original = store.method(:switch!)
    nested = false
    store.define_singleton_method(:switch!) do |*arguments, **options|
      unless nested
        nested = true
        Hosting::Deployer.new(world.deps).run(started["deploy_id"])
      end
      original.call(*arguments, **options)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert nested
    assert(@w.lines.any? { |line| line["event"] == "deploy_duplicate_worker" })
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["succeeded", first["deploy_id"]], deploy.values_at("state", "previous_deploy_id")
    waive(grant["grant_id"])
    @w.run_teardown_worker
    assert_equal first["deploy_id"], @w.store.app(first["app"]["app_id"])["live_deploy_id"]
  end

  # Finding 4: a switch made again for a deploy already switched (two
  # deliveries that both reached it) returns the original predecessor and
  # never records the deploy as its own.
  def test_a_repeated_switch_keeps_the_original_predecessor
    first = @w.deploy!
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    id = started["deploy_id"]
    store = @w.store
    original = store.method(:switch!)
    again = nil
    store.define_singleton_method(:switch!) do |deploy, name, **options|
      original.call(deploy, name, **options)
      # The second delivery read the app live on this deploy.
      again = original.call(deploy, name, **options, live_deploy_id: id,
                                                     replaced: options[:replaced].merge("previous_deploy_id" => id))
    end
    Hosting::Deployer.new(@w.deps).run(id)
    assert_equal first["deploy_id"], again["previous_deploy_id"]
    assert_equal first["deploy_id"], @w.store.deploy(id)["previous_deploy_id"]
  end

  # Finding 5: the switch's answer is lost before it commits, the read
  # back finds it not switched, and the commit lands before the failure
  # is written. The failure must not land on a switched deploy; the
  # deploy goes on to its receipt.
  def test_a_switch_that_commits_after_its_read_back_is_not_failed
    @w.deploy!
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    kv = @w.kv
    store = @w.store
    original = kv.method(:write_all)
    pending = nil
    kv.define_singleton_method(:write_all) do |writes, **options|
      if pending.nil? && writes.any? { |write| write.dig(:set, "switched") }
        pending = [writes, options]
        raise "made-up lost answer"
      end
      original.call(writes, **options)
    end
    failing = store.method(:fail_deploy)
    store.define_singleton_method(:fail_deploy) do |*arguments, **options|
      if pending
        original.call(pending[0], **pending[1]) # the commit lands now
        pending = false
      end
      failing.call(*arguments, **options)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal false, pending
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal "succeeded", deploy["state"]
    refute_nil deploy["receipt"]
  end

  # Finding 3: a Waive that read the grant unbound revokes it without
  # failing the deploy, which a start then binds. The publication's claim
  # checks the revocation, so no version is published.
  def test_no_version_is_published_under_a_revoked_grant
    @w.deploy!
    grant, started = started_deploy(digest: World::OTHER_DIGEST)
    kv = @w.kv
    store = @w.store
    revoke = lambda do |set|
      return unless set.key?("publishing_until") && !store.grant(grant["grant_id"])["revoked"]
      kv.update(:records, { "pk" => "GRANT##{grant["grant_id"]}", "sk" => "GRANT" }, set: { "revoked" => true })
    end
    update = kv.method(:update)
    kv.define_singleton_method(:update) do |table, key, set: {}, **options|
      revoke.call(set)
      update.call(table, key, set: set, **options)
    end
    checked = kv.method(:update_checked)
    kv.define_singleton_method(:update_checked) do |table, key, set: {}, **options|
      revoke.call(set)
      checked.call(table, key, set: set, **options)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert @w.store.grant(grant["grant_id"])["revoked"]
    assert_equal 1, @w.journal.count { |step| step[0] == :publish }, "a version was published under a revoked grant"
    assert_equal "superseded", @w.store.deploy(started["deploy_id"]).dig("failure", "code")
  end

  # Finding 7: two starts at once; the one that loses the bind answers the
  # winner's deploy, and when the winner stopped before asking its worker
  # (it bound, then its answer was lost), the loser asks it.
  def test_a_start_that_loses_the_bind_asks_the_queued_deploys_worker
    _, grant = @w.grant
    @w.registry.push(grant["app"]["app_id"], World::DIGEST)
    store = @w.store
    original = store.method(:bind_deploy)
    winner = nil
    store.define_singleton_method(:bind_deploy) do |grant_id, deploy|
      unless winner
        winner = deploy.merge("deploy_id" => Hosting::Ids.deploy_id)
        original.call(grant_id, winner) # the other start, which then stopped
      end
      original.call(grant_id, deploy)
    end
    status, deploy = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    assert_equal [200, winner["deploy_id"]], [status, deploy["deploy_id"]]
    assert(@w.functions.async.any? { |name, payload| name == "leverage-hosting-deploy" && payload["deploy_id"] == winner["deploy_id"] },
           "the winner's worker is asked")
  end

  private

  def failing_receipts
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    -> { signer.define_singleton_method(:sign, original) }
  end
end
