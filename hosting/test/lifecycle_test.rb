require_relative "test_helper"
require_relative "../lib/hosting/aws/dynamo"

# What happens to a deploy or a removal that does not end cleanly: a step
# that fails after the switch, a redeploy's old version, a removal whose
# worker gave up, a deploy whose worker died, and an app made halfway
# (HA-11, HA-18, HA-24; hosting-api.md, "The deploy object" and "Remove a
# task's app").
class LifecycleTest < Minitest::Test
  def setup
    @w = World.new
  end

  # HA-11: a redeploy that went live and then could not sign its receipt
  # is failed, but it is what answers, and the app was live before it.
  # Waive keeps the app, its function and its database.
  def test_waiving_an_update_that_failed_after_its_switch_keeps_the_app_and_its_data
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal ["failed", World::OTHER_DIGEST], [failed["state"], failed["app"]["live_image_digest"]]

    status, body = @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                           { "action_id" => World::ACTION, "grant_id" => failed["grant_id"] })
    @w.run_teardown_worker
    assert_equal [200, "deploy", "done", "live"],
                 [status, body["removal"]["scope"], body["removal"]["state"], body["app"]["state"]]
    assert_equal "live", @w.store.app(app_id)["state"]
    refute_nil @w.functions.functions["app-#{app_id}"], "the function stays"
    assert_includes @w.database.databases.keys, "app_#{app_id}", "the database stays"
    refute @w.database.statements.any? { |statement| statement.start_with?("DROP") }
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST), "the live image stays"
  end

  # A first deploy that went live and then failed has nothing earlier to
  # keep: Waive takes the whole app, as before.
  def test_waiving_a_first_deploy_that_failed_after_its_switch_removes_the_app
    @w.signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    failed = @w.deploy!
    status, body = @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                           { "action_id" => World::ACTION, "grant_id" => failed["grant_id"] })
    assert_equal [202, "app"], [status, body["removal"]["scope"]]
  end

  # Deleting the previous version or image cannot fail a deploy that is
  # live and signed: it is logged.
  def test_a_failed_cleanup_does_not_fail_the_deploy
    @w.deploy!
    @w.registry.define_singleton_method(:delete_image) { |*| raise "made-up ECR failure" }
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    assert Hosting::Receipt.valid?(second["receipt"], @w.public_keys)
    assert(@w.lines.any? { |line| line["event"] == "deploy_cleanup_failed" })
  end

  # Each router keeps a name entry for Router::CACHE_SECONDS and may then
  # wait Router::OTHER_WAIT on the version it read, so the previous version
  # goes only after both, and after the receipt is signed.
  def test_a_redeploy_keeps_the_previous_version_until_routers_have_moved
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    switched_at = nil
    store = @w.store
    world = @w
    original = store.method(:update_name)
    store.define_singleton_method(:update_name) do |name, **options|
      switched_at ||= world.time if options.dig(:set, "state") == "live"
      original.call(name, **options)
    end
    deleted_at = nil
    signed_at = nil
    functions = @w.functions
    original_delete = functions.method(:delete_version)
    functions.define_singleton_method(:delete_version) do |name, version|
      deleted_at = world.time
      original_delete.call(name, version)
    end
    signer = @w.signer
    original_sign = signer.method(:sign)
    signer.define_singleton_method(:sign) do |*args|
      signed_at = world.time
      original_sign.call(*args)
    end
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    assert deleted_at, "the previous version is deleted"
    assert_operator deleted_at - switched_at, :>=, Hosting::Router::CACHE_SECONDS + Hosting::Router::OTHER_WAIT
    assert_operator signed_at, :<, deleted_at, "the receipt does not wait for the cleanup"
    assert_nil @w.registry.image(app_id, World::DIGEST)
  end

  def test_a_static_redeploy_keeps_the_previous_files_until_routers_have_moved
    first = @w.deploy!(manifest: { "stack" => "static_site" })
    app_id = first["app"]["app_id"]
    old_prefix = "sites/#{app_id}/#{first["deploy_id"]}/"
    switched_at = nil
    world = @w
    store = @w.store
    original = store.method(:update_name)
    store.define_singleton_method(:update_name) do |name, **options|
      switched_at = world.time if options.dig(:set, "state") == "live"
      original.call(name, **options)
    end
    deleted_at = nil
    sites = @w.sites
    original_delete = sites.method(:delete_prefix)
    sites.define_singleton_method(:delete_prefix) do |prefix|
      deleted_at = world.time if prefix == old_prefix
      original_delete.call(prefix)
    end
    second = @w.deploy!(digest: World::OTHER_DIGEST, manifest: { "stack" => "static_site" })
    assert_equal "succeeded", second["state"]
    assert deleted_at, "the previous files are deleted"
    assert_operator deleted_at - switched_at, :>=, Hosting::Router::CACHE_SECONDS + Hosting::Router::OTHER_WAIT
    assert_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(old_prefix)}/)
  end

  # A worker stopped during the wait (its timeout) leaves the cleanup to
  # its retry, which runs it although the deploy has succeeded.
  def test_a_retry_of_a_succeeded_deploy_finishes_its_cleanup
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    world = @w
    stopped = false
    @w.deps.sleeper = lambda do |seconds|
      unless stopped
        stopped = true
        raise "made-up worker timeout"
      end
      world.time += seconds
    end
    _, grant = @w.grant(digest: World::OTHER_DIGEST)
    @w.registry.push(app_id, World::OTHER_DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::OTHER_DIGEST })
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal "succeeded", @w.store.deploy(started["deploy_id"])["state"]
    refute_nil @w.registry.image(app_id, World::DIGEST), "not cleaned yet"
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_nil @w.registry.image(app_id, World::DIGEST)
    refute @w.functions.functions["app-#{app_id}"][:versions].key?("1")
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("2")
  end

  # A removal whose teardown worker failed every attempt is started again
  # by the next Remove app once the worker's own time has passed, and
  # gives its place back when it ends.
  def test_a_removal_whose_worker_gave_up_is_started_again
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    remove = -> { @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove", { "action_id" => World::ACTION }) }
    teardown_jobs = -> { @w.functions.async.count { |name, payload| name == "leverage-hosting-teardown" && payload["remove_app"] } }
    assert_equal 202, remove.call.first
    assert_equal 1, teardown_jobs.call
    @w.functions.async.clear # every attempt of the worker failed
    assert_equal 202, remove.call.first
    assert_equal 0, teardown_jobs.call, "the helper's polls do not start a second worker while the first may still run"
    @w.time += Hosting::Remover::RESTART_AFTER + 1
    status, body = remove.call
    assert_equal [202, "running"], [status, body["removal"]["state"]]
    assert_equal 1, teardown_jobs.call
    assert(@w.lines.any? { |line| line["event"] == "removal_restarted" && line["app_id"] == app_id })
    @w.run_teardown_worker
    status, body = remove.call
    assert_equal [200, "done", "removed"], [status, body["removal"]["state"], body["app"]["state"]]
    assert_nil @w.functions.functions["app-#{app_id}"]
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"], "the place is given back"
  end

  # An admin's Take down of an app stuck removing starts it again too.
  def test_a_take_down_starts_a_stuck_removal_again
    app_id = @w.deploy!["app"]["app_id"]
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    @w.functions.async.clear
    @w.time += Hosting::Remover::RESTART_AFTER + 1
    @w.admin_call("POST", "/admin/v1/apps/#{app_id}/take-down", {})
    @w.run_teardown_worker
    assert_equal "removed", @w.store.app(app_id)["state"]
  end

  # The same for a Waive's removal of one deploy.
  def test_a_deploy_removal_whose_worker_gave_up_is_started_again
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => qualifier == "2" ? 500 : 200, "body" => "" })
    end
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    remove = lambda do
      @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
              { "action_id" => World::ACTION, "grant_id" => failed["grant_id"] })
    end
    jobs = -> { @w.functions.async.count { |name, payload| name == "leverage-hosting-teardown" && payload["remove_deploy"] } }
    assert_equal 202, remove.call.first
    @w.functions.async.clear
    assert_equal 202, remove.call.first
    assert_equal 0, jobs.call
    @w.time += Hosting::Remover::RESTART_AFTER + 1
    assert_equal 202, remove.call.first
    assert_equal 1, jobs.call
    @w.run_teardown_worker
    status, body = remove.call
    assert_equal [200, "done", "live"], [status, body["removal"]["state"], body["app"]["state"]]
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST)
  end

  # No deploy worker runs longer than its 900-second timeout, and each
  # step stamps its start, so a deploy whose step began 20 minutes ago and
  # has not finished has no worker: it is reported failed, and a late
  # worker (a retry or a throttled event) does nothing.
  def test_a_deploy_without_a_worker_is_failed_after_twenty_minutes
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    @w.registry.push(app_id, World::DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    @w.time += Hosting::Store::DEPLOY_STALE_SECONDS - 1
    assert_equal "queued", @w.call("GET", "/v1/deploys/#{started["deploy_id"]}").last["state"]
    @w.time += 2
    deploy = @w.call("GET", "/v1/deploys/#{started["deploy_id"]}").last
    assert_equal ["failed", "internal"], [deploy["state"], deploy.dig("failure", "code")]
    refute_nil deploy["finished_at"]
    @w.journal.clear
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    refute @w.journal.any? { |entry| %i[publish sql invoke].include?(entry.first) }, "the late worker does nothing"
    assert_equal "failed", @w.store.deploy(started["deploy_id"])["state"]
    # The same grant answers with that failed deploy, so Try again asks
    # for a new grant.
    status, again = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    assert_equal [200, "failed"], [status, again["state"]]
  end

  # A worker that read the deploy before it was failed does not bring it
  # back to running.
  def test_a_worker_does_not_overwrite_a_failed_deploy
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    @w.registry.push(app_id, World::DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    deploy_id = started["deploy_id"]
    store = @w.store
    registry = @w.registry
    original = registry.method(:image)
    registry.define_singleton_method(:image) do |*args|
      store.update_deploy(deploy_id, set: { "state" => "failed", "failure" => { "code" => "internal", "message" => "m" } })
      original.call(*args)
    end
    @w.journal.clear
    Hosting::Deployer.new(@w.deps).run(deploy_id)
    assert_equal "failed", @w.store.deploy(deploy_id)["state"]
    refute @w.journal.any? { |entry| %i[publish sql].include?(entry.first) }
  end


  # --- A new app is one write (HA-18, HA-26) -------------------------------

  # A write of the new app that fails or times out before it commits takes
  # no place, claims no name and binds no task: a one-place account can
  # make its app on the next grant.
  def test_a_failed_write_of_a_new_app_leaves_nothing_behind
    kv = @w.kv
    original = kv.method(:write_all)
    kv.define_singleton_method(:write_all) { |*| raise Seahorse::Client::NetworkingError, StandardError.new("made-up timeout") }
    assert_equal 500, @w.grant.first
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"]
    assert_empty @w.kv.scan(:names)
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, World::TASK)
    kv.define_singleton_method(:write_all, original)
    status, body = @w.grant
    assert_equal [201, true], [status, body["new_app"]]
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"]
  end

  # The repository is made on every grant, so one whose call failed is
  # made by the next grant, before the push.
  def test_a_grant_makes_a_repository_an_earlier_grant_failed_to_make
    registry = @w.registry
    original = registry.method(:ensure_repository)
    registry.define_singleton_method(:ensure_repository) { |*| raise "made-up ECR failure" }
    assert_equal 500, @w.grant.first
    registry.define_singleton_method(:ensure_repository, original)
    status, body = @w.grant
    assert_equal 201, status
    assert registry.repositories[body["app"]["app_id"]], "the repository is made"
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"], "one place, for the one app"
  end

  # A name already given out is refused inside the same write, and the
  # next name is tried; nothing of the refused try stays.
  def test_a_taken_name_is_tried_again_in_the_same_write
    taken = []
    kv = @w.kv
    original = kv.method(:write_all)
    kv.define_singleton_method(:write_all) do |writes|
      name = writes[1][:item]["name"]
      if taken.empty?
        taken << name
        kv.put(:names, { "name" => name, "app_id" => "aaaaaaaaaaaa", "state" => "removed" })
      end
      original.call(writes)
    end
    status, body = @w.grant
    assert_equal 201, status
    refute_equal taken.first, body["app"]["name"]
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"]
  end

  # On DynamoDB: the place, the name, the binding and the app are one
  # TransactWriteItems, and a cancellation says which condition failed.
  def test_a_new_app_is_one_transaction_on_dynamodb
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    store = Hosting::Store.new(Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" }))
    app = { "app_id" => "k7q2m4xpa3bd", "account_id" => World::ACCOUNT, "workspace_id" => World::WORKSPACE,
            "task_id" => World::TASK, "state" => "reserved" }
    entry = { "name" => "pocket-to-do-ab12", "app_id" => "k7q2m4xpa3bd" }
    assert_equal :created, store.create_app(app, entry, limit: 1)
    assert_equal [:transact_write_items], client.api_requests.map { |request| request[:operation_name] }
    place, name, binding, record = client.api_requests.last[:params][:transact_items]
    assert_equal "r", place[:update][:table_name]
    assert_match(/ADD #a0 :a0/, place[:update][:update_expression])
    assert_match(/< :c/, place[:update][:condition_expression])
    assert_equal ["n", "attribute_not_exists(#c1)"], name[:put].values_at(:table_name, :condition_expression)
    assert_equal({ s: "TASK##{World::ACCOUNT}##{World::WORKSPACE}##{World::TASK}" }, binding[:put][:item]["pk"])
    assert_equal "attribute_not_exists(#c1)", binding[:put][:condition_expression]
    assert_equal({ s: "APP#k7q2m4xpa3bd" }, record[:put][:item]["pk"])
    assert_nil record[:put][:condition_expression]

    reasons = lambda do |*codes|
      Aws::DynamoDB::Errors::TransactionCanceledException.new(
        nil, "cancelled", cancellation_reasons: codes.map { |code| Aws::DynamoDB::Types::CancellationReason.new(code: code) }
      )
    end
    client.stub_responses(:transact_write_items, reasons.call("None", "None", "ConditionalCheckFailed", "None"))
    assert_equal :task_bound, store.create_app(app, entry, limit: 1)
    client.stub_responses(:transact_write_items, reasons.call("ConditionalCheckFailed", "ConditionalCheckFailed", "None", "None"))
    assert_equal :limit, store.create_app(app, entry, limit: 1)
    client.stub_responses(:transact_write_items, reasons.call("None", "ConditionalCheckFailed", "None", "None"))
    assert_equal :name_taken, store.create_app(app, entry, limit: 1)
    client.stub_responses(:transact_write_items, reasons.call("None", "TransactionConflict", "None", "None"))
    assert_raises(Hosting::Busy) { store.create_app(app, entry, limit: 1) }
    assert_equal :limit, store.create_app(app, entry, limit: 0)
  end

  def test_the_fake_store_refuses_a_second_app_for_a_task_and_writes_nothing_of_it
    app = { "app_id" => "k7q2m4xpa3bd", "account_id" => World::ACCOUNT, "workspace_id" => World::WORKSPACE,
            "task_id" => World::TASK, "state" => "reserved" }
    assert_equal :created, @w.store.create_app(app, { "name" => "one-aaaa" }, limit: 5)
    assert_equal :task_bound, @w.store.create_app(app.merge("app_id" => "aaaaaaaaaaaa"), { "name" => "two-aaaa" }, limit: 5)
    assert_nil @w.store.app("aaaaaaaaaaaa"), "nothing of the refused app is written"
    assert_nil @w.store.name("two-aaaa")
    assert_equal 1, @w.store.account(World::ACCOUNT)["places"]
  end
end
