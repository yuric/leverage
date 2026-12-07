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

  def waive(grant_id)
    @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
            { "action_id" => World::ACTION, "grant_id" => grant_id })
  end

  def failing_receipts
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    -> { signer.define_singleton_method(:sign, original) }
  end

  # HA-11: a redeploy that went live and then could not sign its receipt
  # is failed, and it is what answers. Waive tears down only what it made:
  # the route and the app go back to the version that was live before,
  # which serves again with its database, and the failed version and its
  # image go.
  def test_waiving_an_update_that_failed_after_its_switch_puts_the_earlier_version_back
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    name = first["app"]["name"]
    restore_receipts = failing_receipts
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    restore_receipts.call
    assert_equal ["failed", World::OTHER_DIGEST], [failed["state"], failed["app"]["live_image_digest"]]
    assert_equal "2", @w.store.name(name)["target"], "the failed version answers"

    status, body = waive(failed["grant_id"])
    assert_equal [202, "deploy", "running"], [status, body["removal"]["scope"], body["removal"]["state"]]
    @w.run_teardown_worker
    status, body = waive(failed["grant_id"])
    assert_equal [200, "deploy", "done", "live", World::DIGEST],
                 [status, body["removal"]["scope"], body["removal"]["state"], body["app"]["state"], body["app"]["live_image_digest"]]

    app = @w.store.app(app_id)
    assert_equal [first["deploy_id"], "1", World::DIGEST, World::WEB_APP],
                 app.values_at("live_deploy_id", "live_version", "live_digest", "manifest")
    assert_equal ["live", "1"], @w.store.name(name).values_at("state", "target")
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    @w.journal.clear
    @w.visit("GET", "#{name}.apps.example", "/")
    assert_equal ["1"], @w.journal.select { |entry| entry.first == :invoke }.map { |entry| entry[2] }, "the earlier version serves"
    versions = @w.functions.functions["app-#{app_id}"][:versions]
    assert versions.key?("1")
    refute versions.key?("2"), "the failed version goes"
    refute_nil @w.registry.image(app_id, World::DIGEST), "the earlier image stays"
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST), "the failed image goes"
    assert_includes @w.database.databases.keys, "app_#{app_id}", "the database stays"
    refute @w.database.statements.any? { |statement| statement.start_with?("DROP") }
    assert(@w.lines.any? { |line| line["event"] == "deploy_restored" })
  end

  # A first deploy that went live and then failed. The app has been
  # live only through that grant's deploy, and no other grant has a part
  # in it, so the removal of that grant's deploy takes the whole app
  # (ADR 0035, item 5).
  def test_waiving_a_first_deploy_that_failed_after_its_switch_removes_the_app
    @w.signer.define_singleton_method(:sign) { |*| raise "made-up KMS failure" }
    failed = @w.deploy!
    app = @w.store.app(failed["app"]["app_id"])
    assert_equal [true, failed["grant_id"], nil],
                 app.values_at(Hosting::Store::LIVE_BEFORE, Hosting::Store::FIRST_LIVE_GRANT, Hosting::Store::LIVE_AGAIN)
    status, body = waive(failed["grant_id"])
    assert_equal [202, "app"], [status, body["removal"]["scope"]]
  end

  # The sequence of the sixth review's finding 1. A first deploy
  # succeeds: it switched, so the app has been live. The Mac refuses its
  # receipt, and the owner's Remove app is sent with the deploy's grant.
  # The removal takes the whole app: the function, the database and the
  # login go, the name is retired and the place is released, and only
  # then is the removal answered done.
  def test_remove_app_after_a_first_deploys_refused_receipt_releases_the_place
    deploy = @w.deploy!
    assert_equal "succeeded", deploy["state"]
    app_id = deploy["app"]["app_id"]
    name = deploy["app"]["name"]
    places = @w.store.web_app_places_taken
    account_places = @w.store.account(World::ACCOUNT)["places"]
    @w.database.rows["app_#{app_id}"] << "what the only live version stored"

    status, body = waive(deploy["grant_id"])
    assert_equal [202, "app", "running"], [status, body["removal"]["scope"], body["removal"]["state"]]
    @w.run_teardown_worker
    status, body = waive(deploy["grant_id"])
    assert_equal [200, "app", "done", "removed"], [status, body["removal"]["scope"], body["removal"]["state"], body["app"]["state"]]
    assert_equal "removed", @w.store.app(app_id)["state"]
    refute @w.functions.function_exists?(Hosting::Deployer.function_name(app_id))
    assert_empty @w.database.databases
    assert_empty @w.database.roles
    assert_equal "removed", @w.store.name(name)["state"], "the name is retired"
    assert_equal places - 1, @w.store.web_app_places_taken
    assert_equal account_places - 1, @w.store.account(World::ACCOUNT)["places"]
    status, = @w.grant(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    assert_equal 201, status, "the owner's next app is admitted"
  end

  # A Waive of the deploy that answers, whose restore and withdrawal are
  # both refused while the app still answers with it: a refused write
  # says only that something was not as read. The removal is not
  # recorded done; its next run reads again and puts the earlier
  # version back.
  def test_a_waive_is_not_done_while_the_waived_deploy_still_answers
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    waive(second["grant_id"])
    store = @w.store
    originals = %i[restore! withdraw_route!].to_h { |name| [name, store.method(name)] }
    originals.each_key { |name| store.define_singleton_method(name) { |*, **| raise Hosting::ConditionFailed, "made-up refusal" } }
    assert_raises(Hosting::RemovalUnfinished) { @w.run_teardown_worker }
    originals.each { |name, original| store.define_singleton_method(name, original) }
    assert_equal "running", @w.store.grant(second["grant_id"])["removal"]
    assert_equal ["live", second["deploy_id"]], @w.store.app(app_id).values_at("state", "live_deploy_id")
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("2"), "the version that answers is not deleted"

    Hosting::TeardownWorker.run(@w.deps, { "remove_deploy" => second["grant_id"] })
    assert_equal "done", @w.store.grant(second["grant_id"])["removal"]
    assert_equal ["live", first["deploy_id"]], @w.store.app(app_id).values_at("state", "live_deploy_id")
  end

  # The same once a second grant's deploy has been live: the app is no
  # longer one deploy's alone. The removal of the newer deploy puts the
  # earlier version back, and that of the earlier one takes nothing of
  # the app; neither is answered with the app removed.
  def test_removing_one_deploy_of_an_app_two_deploys_were_live_on_keeps_the_app
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal true, @w.store.app(app_id)[Hosting::Store::LIVE_AGAIN]
    [second, first].each do |deploy|
      status, body = waive(deploy["grant_id"])
      assert_equal "deploy", body["removal"]["scope"], status
      @w.run_teardown_worker
      refute_includes %w[removing removed], @w.store.app(app_id)["state"]
    end
    assert_includes @w.database.databases.keys, "app_#{app_id}"
  end

  # Deleting an earlier version or image cannot fail a deploy that is
  # live and signed: it is logged.
  def test_a_failed_cleanup_does_not_fail_the_deploy
    @w.deploy!
    @w.deploy!(digest: World::OTHER_DIGEST)
    @w.registry.define_singleton_method(:delete_image) { |*| raise "made-up ECR failure" }
    third = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
    assert Hosting::Receipt.valid?(third["receipt"], @w.public_keys)
    assert(@w.lines.any? { |line| line["event"] == "deploy_cleanup_failed" })
  end

  # Each router keeps a name entry for Router::CACHE_SECONDS and may then
  # wait Router::OTHER_WAIT on the version it read, so an earlier version
  # goes only after both, and after the receipt is signed. The version a
  # redeploy replaced stays, so a Waive can put it back; the next
  # redeploy's cleanup deletes it.
  def test_a_redeploy_keeps_the_previous_version_until_routers_have_moved
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("1"), "the replaced version stays"
    refute_nil @w.registry.image(app_id, World::DIGEST)
    switched_at = nil
    store = @w.store
    world = @w
    original = store.method(:switch!)
    store.define_singleton_method(:switch!) do |*args, **options|
      switched_at ||= world.time
      original.call(*args, **options)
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
    third = @w.deploy!(digest: World::THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
    assert deleted_at, "the version two back is deleted"
    assert_operator deleted_at - switched_at, :>=, Hosting::Router::CACHE_SECONDS + Hosting::Router::OTHER_WAIT
    assert_operator signed_at, :<, deleted_at, "the receipt does not wait for the cleanup"
    refute @w.functions.functions["app-#{app_id}"][:versions].key?("1")
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("2")
    assert_nil @w.registry.image(app_id, World::DIGEST)
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST)
  end

  def test_a_static_redeploy_keeps_the_previous_files_until_routers_have_moved
    static = { "stack" => "static_site" }
    first = @w.deploy!(manifest: static)
    app_id = first["app"]["app_id"]
    old_prefix = "sites/#{app_id}/#{first["deploy_id"]}/"
    second = @w.deploy!(digest: World::OTHER_DIGEST, manifest: static)
    refute_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(old_prefix)}/), "the replaced files stay"
    switched_at = nil
    world = @w
    store = @w.store
    original = store.method(:switch!)
    store.define_singleton_method(:switch!) do |*args, **options|
      switched_at = world.time
      original.call(*args, **options)
    end
    deleted_at = nil
    sites = @w.sites
    original_delete = sites.method(:delete_prefix)
    sites.define_singleton_method(:delete_prefix) do |prefix|
      deleted_at = world.time if prefix == old_prefix
      original_delete.call(prefix)
    end
    third = @w.deploy!(digest: World::THIRD_DIGEST, manifest: static)
    assert_equal "succeeded", third["state"]
    assert deleted_at, "the files two back are deleted"
    assert_operator deleted_at - switched_at, :>=, Hosting::Router::CACHE_SECONDS + Hosting::Router::OTHER_WAIT
    assert_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(old_prefix)}/)
    refute_empty @w.sites.objects.keys.grep(%r{\Asites/#{app_id}/#{second["deploy_id"]}/})
  end

  # A worker stopped during the wait (its timeout) leaves the cleanup to
  # its retry, which runs it although the deploy has succeeded.
  def test_a_retry_of_a_succeeded_deploy_finishes_its_cleanup
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    world = @w
    stopped = false
    @w.deps.sleeper = lambda do |seconds|
      unless stopped
        stopped = true
        raise "made-up worker timeout"
      end
      world.time += seconds
    end
    _, grant = @w.grant(digest: THIRD_DIGEST)
    @w.registry.push(app_id, THIRD_DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => THIRD_DIGEST })
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal "succeeded", @w.store.deploy(started["deploy_id"])["state"]
    refute_nil @w.registry.image(app_id, World::DIGEST), "not cleaned yet"
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_nil @w.registry.image(app_id, World::DIGEST)
    refute @w.functions.functions["app-#{app_id}"][:versions].key?("1")
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("2")
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("3")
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

  # --- Deploys no worker will finish (hosting-api.md, "The deploy object") --

  def started_deploy(digest: World::DIGEST)
    _, grant = @w.grant(digest: digest)
    @w.registry.push(grant["app"]["app_id"], digest)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest })
    [grant, started]
  end

  # A worker delivered after the deadline (Lambda held the event back, or
  # a retry after a timeout) fails the deploy before any step: the helper
  # stopped following it 2 minutes after the deadline and reported it
  # failed, so it must not go live afterwards.
  def test_a_worker_delivered_after_the_deadline_fails_the_deploy_and_changes_nothing
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    @w.time += Hosting::Deployer::DEADLINE + 1
    @w.journal.clear
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "internal"], [deploy["state"], deploy.dig("failure", "code")]
    refute @w.journal.any? { |entry| %i[publish sql invoke].include?(entry.first) }, "no step ran"
    app = @w.store.app(app_id)
    assert_equal [first["deploy_id"], World::DIGEST, "1"], app.values_at("live_deploy_id", "live_digest", "live_version")
  end

  # A step that began before the deadline may end after it, but the next
  # one does not begin: a deploy whose migration ends past the deadline
  # never checks its health or switches.
  def test_no_step_up_to_the_switch_begins_after_the_deadline
    _, started = started_deploy
    world = @w
    original = @w.functions.method(:invoke)
    @w.functions.define_singleton_method(:invoke) do |name, qualifier, payload, timeout:|
      world.time += Hosting::Deployer::DEADLINE + 1 if payload == Hosting::AppEvents::MIGRATE
      original.call(name, qualifier, payload, timeout: timeout)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "internal", "migrate"], [deploy["state"], deploy.dig("failure", "code"), deploy["step"]]
    assert_equal "reserved", @w.store.app(started["app"]["app_id"])["state"]
  end

  # A deploy already switched is live: a retry after the deadline goes on
  # to its receipt rather than leave it live on a failed deploy.
  def test_a_switched_deploy_finishes_its_receipt_after_the_deadline
    _, started = started_deploy
    timeout = Class.new(Exception) # rubocop:disable Lint/InheritException
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise timeout, "made-up worker timeout" }
    assert_raises(timeout) { Hosting::Deployer.new(@w.deps).run(started["deploy_id"]) }
    assert_equal [true, "running"], @w.store.deploy(started["deploy_id"]).values_at("switched", "state")
    @w.time += Hosting::Deployer::DEADLINE + 1
    signer.define_singleton_method(:sign, original)
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal "succeeded", @w.store.deploy(started["deploy_id"])["state"]
  end

  # Shared, so a visit reaches the router's invoke with no gate.
  def share_live_app
    status, = @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share",
                      { "action_id" => World::ACTION, "shared" => true })
    assert_equal 200, status
  end

  # The same retry, of a deploy switched onto a version that runs another
  # image (an older worker's, before publications were bound to their
  # update): the version's image is read again before the receipt, so no
  # receipt names a digest the app does not run.
  def test_a_switched_deploy_whose_version_runs_another_image_signs_no_receipt
    _, started = started_deploy
    timeout = Class.new(Exception) # rubocop:disable Lint/InheritException
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise timeout, "made-up worker timeout" }
    assert_raises(timeout) { Hosting::Deployer.new(@w.deps).run(started["deploy_id"]) }
    share_live_app
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal [true, "running"], deploy.values_at("switched", "state")
    name = Hosting::Deployer.function_name(started["app"]["app_id"])
    version = @w.functions.functions.fetch(name)[:versions].fetch(deploy["version"])
    version[:image_uri] = "#{@w.registry.repository_uri(started["app"]["app_id"])}@sha256:#{World::OTHER_DIGEST}"
    signed = []
    signer.define_singleton_method(:sign) do |*args|
      signed << args
      original.call(*args)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_empty signed, "no receipt was signed"
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "function_failed", Hosting::Deployer::IMAGE_MISMATCH],
                 [deploy["state"], deploy.dig("failure", "code"), deploy.dig("failure", "message")]
    assert_nil deploy["receipt"]
    # A first deploy has no earlier version: the route is withdrawn, so
    # the app serves nothing rather than an image no one approved (HA-7).
    app = @w.store.app(started["app"]["app_id"])
    @w.journal.clear
    response = @w.visit("GET", "#{app["name"]}.apps.example", "/", headers: { "accept" => "text/html" })
    assert_equal 404, response.status
    refute @w.journal.any? { |entry| entry[0] == :invoke && entry[1] == name }, "the wrong version is never called"
    assert_equal "reserved", app["state"]
    # Removed, not written as null: DynamoDB keeps a null attribute, which
    # the next switch's "no live deploy" condition (attribute_not_exists)
    # would then refuse.
    live = %w[live_version live_site_prefix live_digest live_deploy_id deployed_at]
    assert_empty live & app.keys
    # The owner's next deploy goes live.
    _, grant = @w.grant(digest: World::THIRD_DIGEST)
    @w.registry.push(grant["app"]["app_id"], World::THIRD_DIGEST)
    _, again = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::THIRD_DIGEST })
    Hosting::Deployer.new(@w.deps).run(again["deploy_id"])
    assert_equal "succeeded", @w.store.deploy(again["deploy_id"])["state"]
  end

  # A redeploy switched onto a version that runs another image, tried
  # again: the version live before it, whose image is read and is its
  # approved one, serves again, as a Waive would put it back.
  def test_a_redeploy_switched_onto_another_image_puts_the_earlier_version_back
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    timeout = Class.new(Exception) # rubocop:disable Lint/InheritException
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise timeout, "made-up worker timeout" }
    assert_raises(timeout) { Hosting::Deployer.new(@w.deps).run(started["deploy_id"]) }
    share_live_app
    signer.define_singleton_method(:sign, original)
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal [true, "2"], deploy.values_at("switched", "version")
    name = Hosting::Deployer.function_name(app_id)
    @w.functions.functions.fetch(name)[:versions].fetch("2")[:image_uri] =
      "#{@w.registry.repository_uri(app_id)}@sha256:#{World::THIRD_DIGEST}"
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal "failed", @w.store.deploy(started["deploy_id"])["state"]
    app = @w.store.app(app_id)
    assert_equal ["live", first["deploy_id"], "1", World::DIGEST],
                 app.values_at("state", "live_deploy_id", "live_version", "live_digest")
    @w.journal.clear
    assert_equal 200, @w.visit("GET", "#{app["name"]}.apps.example", "/").status
    assert_equal ["1"], @w.journal.select { |entry| entry[0] == :invoke && entry[1] == name }.map { |entry| entry[2] }.uniq
  end

  # The same, when the earlier version does not run its own approved
  # image either: nothing is put back, and the route is withdrawn.
  def test_a_redeploy_onto_another_image_whose_earlier_version_is_wrong_too_serves_nothing
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    timeout = Class.new(Exception) # rubocop:disable Lint/InheritException
    signer = @w.signer
    original = signer.method(:sign)
    signer.define_singleton_method(:sign) { |*| raise timeout, "made-up worker timeout" }
    assert_raises(timeout) { Hosting::Deployer.new(@w.deps).run(started["deploy_id"]) }
    share_live_app
    signer.define_singleton_method(:sign, original)
    name = Hosting::Deployer.function_name(app_id)
    versions = @w.functions.functions.fetch(name)[:versions]
    wrong = "#{@w.registry.repository_uri(app_id)}@sha256:#{World::THIRD_DIGEST}"
    versions.fetch("1")[:image_uri] = wrong
    versions.fetch("2")[:image_uri] = wrong
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    app = @w.store.app(app_id)
    assert_equal ["reserved", nil], app.values_at("state", "live_deploy_id")
    @w.journal.clear
    assert_equal 404, @w.visit("GET", "#{app["name"]}.apps.example", "/", headers: { "accept" => "text/html" }).status
    refute @w.journal.any? { |entry| entry[0] == :invoke && entry[1] == name }
  end

  # No step runs longer than the deploy worker's timeout, so a deploy whose
  # step began longer ago than that and a margin has no worker: its own
  # account's read reports it failed, and a late worker does nothing.
  def test_a_deploy_without_a_worker_is_failed_when_its_owner_reads_it
    grant, started = started_deploy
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

  # Another account's read is refused before anything is written: the
  # deploy stays as it was.
  def test_another_accounts_read_of_a_stale_deploy_changes_nothing
    _, started = started_deploy
    @w.time += Hosting::Store::DEPLOY_STALE_SECONDS + 1
    before = @w.store.deploy(started["deploy_id"])
    status, = @w.call("GET", "/v1/deploys/#{started["deploy_id"]}", token: World::OTHER_TOKEN)
    assert_equal 404, status
    assert_equal before, @w.store.deploy(started["deploy_id"])
    refute(@w.lines.any? { |line| line["event"] == "deploy_stale" })
  end

  # Nobody needs to read it: the hourly sweep fails a deploy with no
  # worker left, so it does not stay running.
  def test_the_hourly_sweep_fails_a_deploy_nobody_reads
    _, started = started_deploy
    @w.time += Hosting::Store::DEPLOY_STALE_SECONDS + 1
    Hosting::Jobs.new(@w.deps).figures
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "internal"], [deploy["state"], deploy.dig("failure", "code")]
    assert(@w.lines.any? { |line| line["event"] == "deploy_stale" && line["deploy_id"] == started["deploy_id"] })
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
      name = writes[1][:put] == :names && writes[1][:item]["name"]
      if name && taken.empty?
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

  # The account's count of new names for the UTC day is raised in the same
  # transaction, below Store::NEW_NAMES_PER_DAY, and expires a day after
  # the day ends (HA-30).
  def test_a_new_apps_name_counts_toward_its_accounts_day_in_the_same_transaction
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    clock = -> { Time.utc(2026, 12, 7, 23, 59, 0) }
    store = Hosting::Store.new(Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" }),
                               clock: clock)
    app = { "app_id" => "k7q2m4xpa3bd", "account_id" => World::ACCOUNT, "workspace_id" => World::WORKSPACE,
            "task_id" => World::TASK, "state" => "reserved" }
    entry = { "name" => "pocket-to-do-ab12", "app_id" => "k7q2m4xpa3bd" }
    assert_equal :created, store.create_app(app, entry, limit: 1)
    day = client.api_requests.last[:params][:transact_items].last[:update]
    assert_equal({ "pk" => { s: "ACCOUNT##{World::ACCOUNT}" }, "sk" => { s: "NAMES#2026-12-07" } }, day[:key])
    assert_match(/< :c/, day[:condition_expression])
    assert_includes day[:expression_attribute_values].values, { n: Hosting::Store::NEW_NAMES_PER_DAY.to_s }
    assert_includes day[:expression_attribute_values].values, { n: Time.utc(2026, 12, 9).to_i.to_s }

    reasons = %w[None None None None ConditionalCheckFailed].map { |code| Aws::DynamoDB::Types::CancellationReason.new(code: code) }
    client.stub_responses(:transact_write_items, Aws::DynamoDB::Errors::TransactionCanceledException.new(
      nil, "cancelled", cancellation_reasons: reasons
    ))
    assert_equal :name_limit, store.create_app(app, entry, limit: 1)
  end

  # A web app's transaction holds its web app place fifth and the day's
  # count sixth: a refused count is the day's limit, a refused place is not.
  def test_a_web_apps_day_count_follows_its_web_app_place_on_dynamodb
    client = Aws::DynamoDB::Client.new(stub_responses: true, region: "us-east-1")
    store = Hosting::Store.new(Hosting::AwsAdapters::Dynamo.new(client: client, tables: { names: "n", records: "r", figures: "f" }),
                               clock: -> { Time.utc(2026, 12, 7, 12, 0, 0) })
    app = { "app_id" => "k7q2m4xpa3bd", "account_id" => World::ACCOUNT, "workspace_id" => World::WORKSPACE,
            "task_id" => World::TASK, "state" => "reserved", "stack" => "web_app" }
    entry = { "name" => "pocket-to-do-ab12", "app_id" => "k7q2m4xpa3bd" }
    assert_equal :created, store.create_app(app, entry, limit: 1, web_places: 5)
    items = client.api_requests.last[:params][:transact_items]
    assert_equal 6, items.length
    assert_equal({ s: "WEB_APP_PLACES" }, items[4][:update][:key]["pk"])
    assert_equal({ s: "NAMES#2026-12-07" }, items[5][:update][:key]["sk"])

    cancel = lambda do |*codes|
      client.stub_responses(:transact_write_items, Aws::DynamoDB::Errors::TransactionCanceledException.new(
        nil, "cancelled", cancellation_reasons: codes.map { |code| Aws::DynamoDB::Types::CancellationReason.new(code: code) }
      ))
    end
    cancel.call("None", "None", "None", "None", "None", "ConditionalCheckFailed")
    assert_equal :name_limit, store.create_app(app, entry, limit: 1, web_places: 5)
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

  # --- Waive after a switch: the earlier version comes back (HA-11) -------

  THIRD_DIGEST = World::THIRD_DIGEST

  # A worker stopped right after its switch (its timeout): the retry
  # keeps what the first try recorded as replaced, so a Waive acts on the
  # earlier version, not on its own; and it goes straight to the receipt,
  # with no second migration or health check on the version that serves.
  def test_a_retried_switch_keeps_the_version_it_replaced
    first = @w.deploy!
    _, grant = @w.grant(digest: World::OTHER_DIGEST)
    app_id = grant["app"]["app_id"]
    @w.registry.push(app_id, World::OTHER_DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::OTHER_DIGEST })
    stopped = Class.new(Exception) # rubocop:disable Lint/InheritException
    store = @w.store
    original = store.method(:switch!)
    once = true
    store.define_singleton_method(:switch!) do |*args, **options|
      result = original.call(*args, **options)
      if once
        once = false
        raise stopped, "made-up worker timeout"
      end
      result
    end
    assert_raises(stopped) { Hosting::Deployer.new(@w.deps).run(started["deploy_id"]) }
    assert_equal started["deploy_id"], @w.store.app(app_id)["live_deploy_id"], "the app switched"
    @w.journal.clear
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_empty @w.journal.select { |entry| entry.first == :invoke }, "no second migration or health check"
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["succeeded", first["deploy_id"], "1", World::DIGEST],
                 deploy.values_at("state", "previous_deploy_id", "previous_version", "previous_digest")
    assert Hosting::Receipt.valid?(deploy["receipt"], @w.public_keys)
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("1"), "the replaced version stays"
    assert @w.functions.functions["app-#{app_id}"][:versions].key?("2")
  end

  # A Waive never undoes a later deploy: once another deploy is live, the
  # failed one's version and image go, and the later one stays.
  def test_a_waive_after_a_later_deploy_leaves_the_later_deploy_live
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    restore_receipts = failing_receipts
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    restore_receipts.call
    later = @w.deploy!(digest: THIRD_DIGEST)
    assert_equal "succeeded", later["state"]
    waive(failed["grant_id"])
    @w.run_teardown_worker
    app = @w.store.app(app_id)
    assert_equal [later["deploy_id"], THIRD_DIGEST], app.values_at("live_deploy_id", "live_digest")
    assert_equal @w.store.app(app_id)["live_version"], @w.store.name(app["name"])["target"]
    refute_nil @w.registry.image(app_id, THIRD_DIGEST)
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST)
  end

  # The restore writes only while the app is still live on the failed
  # deploy: a later deploy's switch that came first stays.
  def test_a_restore_that_a_later_switch_beat_changes_nothing
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    restore_receipts = failing_receipts
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    restore_receipts.call
    app = @w.store.app(app_id)
    # A later deploy switches between the Waive's read and its writes.
    @w.store.update_name(app["name"], set: { "target" => "9" })
    @w.store.update_app(app_id, set: { "live_version" => "9", "live_deploy_id" => "deploy_later" })
    restored = Hosting::Remover.new(@w.deps).restore_previous!(app, @w.store.deploy(failed["deploy_id"]))
    assert_equal ["9", "deploy_later"], restored.values_at("live_version", "live_deploy_id")
    assert_equal "9", @w.store.name(app["name"])["target"]
  end

  # The same for a shared static site: the edge names the earlier files
  # again, and the failed deploy's files go only after that.
  def test_waiving_a_static_update_that_failed_after_its_switch_puts_the_earlier_files_back
    static = { "stack" => "static_site" }
    first = @w.deploy!(manifest: static)
    app_id = first["app"]["app_id"]
    name = first["app"]["name"]
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    earlier = "sites/#{app_id}/#{first["deploy_id"]}/"
    restore_receipts = failing_receipts
    failed = @w.deploy!(manifest: static, digest: World::OTHER_DIGEST)
    restore_receipts.call
    later = "sites/#{app_id}/#{failed["deploy_id"]}/"
    assert_equal({ name => later }, @w.edge.entries)
    @w.journal.clear
    waive(failed["grant_id"])
    @w.run_teardown_worker
    assert_equal({ name => earlier }, @w.edge.entries)
    assert_equal earlier, @w.store.app(app_id)["live_site_prefix"]
    refute_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(earlier)}/), "the earlier files stay"
    assert_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(later)}/), "the failed deploy's files go"
    moved = @w.journal.index([:edge_put, name, earlier])
    deleted = @w.journal.index([:delete_prefix, later])
    assert moved && deleted && moved < deleted
  end

  # --- An image a newer grant names stays (A, then B, then A again) ---------

  # A redeploy from B to C deletes A's image some 95 seconds after its
  # receipt. A grant for A again, issued in that time, with its deploy
  # started, keeps A's image, and that deploy goes live.
  def test_a_cleanup_keeps_an_image_a_newer_deploy_names
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    world = @w
    again = nil
    pause = Hosting::Deployer.cleanup_pause
    @w.deps.sleeper = lambda do |seconds|
      if seconds == pause && again.nil?
        _, grant = world.grant(digest: World::DIGEST)
        world.registry.push(app_id, World::DIGEST, files: {})
        again = world.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST }).last
      end
      world.time += seconds
    end
    third = @w.deploy!(digest: THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
    refute_nil again, "the fourth deploy started during the cleanup's pause"
    refute_nil @w.registry.image(app_id, World::DIGEST), "the image the fourth deploy names stays"

    Hosting::Deployer.new(@w.deps).run(again["deploy_id"])
    fourth = @w.store.deploy(again["deploy_id"])
    assert_equal "succeeded", fourth["state"]
    assert_equal [again["deploy_id"], World::DIGEST], @w.store.app(app_id).values_at("live_deploy_id", "live_digest")
    refute_nil @w.registry.image(app_id, World::DIGEST)
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST), "B's image goes once nothing names it"
    refute_nil @w.registry.image(app_id, THIRD_DIGEST), "C's stays, for a Waive of A again"
  end

  # A grant issued while its digest's image is being deleted is refused
  # with a retry; once the deletion is over it is issued.
  def test_a_grant_waits_for_the_deletion_of_its_digest
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    @w.registry.push(app_id, World::DIGEST)
    app = @w.store.app(app_id)
    @w.store.begin_image_delete(app_id, World::DIGEST, app["latest_grant_id"], "worker1", live_deploy_id: app["live_deploy_id"])
    status, body = @w.grant(digest: World::DIGEST)
    assert_equal [503, "unavailable"], [status, body.dig("error", "code")]
    assert_equal second["grant_id"], @w.store.app(app_id)["latest_grant_id"], "the newest grant is unchanged"
    @w.store.end_image_delete(app_id, World::DIGEST, "worker1")
    assert_equal 201, @w.grant(digest: World::DIGEST).first
  end

  # And the deletion is refused once a newer grant names the digest.
  def test_a_deletion_is_refused_once_a_newer_grant_names_the_digest
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    @w.registry.push(app_id, World::DIGEST)
    read_grant = @w.store.app(app_id)["latest_grant_id"]
    assert_equal 201, @w.grant(digest: World::DIGEST).first
    live = @w.store.app(app_id)["live_deploy_id"]
    assert_raises(Hosting::ConditionFailed) { @w.store.begin_image_delete(app_id, World::DIGEST, read_grant, "worker1", live_deploy_id: live) }
  end

  # Try again issues a new grant for the same digest: a Waive of the
  # failed deploy, after it, keeps the image.
  def test_a_waive_keeps_an_image_a_newer_grant_names
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => qualifier == "2" ? 500 : 200, "body" => "" })
    end
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "failed", failed["state"]
    assert_equal 201, @w.grant(digest: World::OTHER_DIGEST).first
    waive(failed["grant_id"])
    @w.run_teardown_worker
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    refute @w.functions.functions["app-#{app_id}"][:versions].key?("2"), "the failed version goes"
  end

  # --- A shared site's files stay while the edge names them ---------------

  # The edge's updates to two redeploys' files failed: CloudFront still
  # reads the first files, uncached requests included, so the second
  # redeploy's cleanup keeps them: the key value store itself still names
  # them. The hourly mend moves the edge, and the sweep then hands the
  # cleanup to a teardown worker, which deletes them once two looks a
  # settling time apart found the store no longer naming them.
  def test_a_failed_edge_update_keeps_a_shared_sites_previous_files
    static = { "stack" => "static_site" }
    first = @w.deploy!(manifest: static)
    app_id = first["app"]["app_id"]
    name = first["app"]["name"]
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    earlier = "sites/#{app_id}/#{first["deploy_id"]}/"
    edge = @w.edge
    original_put = edge.method(:put)
    edge.define_singleton_method(:put) { |*| raise "made-up key value store failure" }
    @w.deploy!(manifest: static, digest: World::OTHER_DIGEST)
    third = @w.deploy!(manifest: static, digest: THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
    assert_equal({ name => earlier }, @w.edge.entries, "the edge still names the first files")
    refute_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(earlier)}/), "so they stay"
    refute @w.store.deploy(third["deploy_id"])["cleaned_up"]
    assert(@w.lines.any? { |line| line["event"] == "deploy_cleanup_pending" })

    edge.define_singleton_method(:put, original_put)
    @w.time += Hosting::Jobs::CLEANUP_RETRY_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    latest = "sites/#{app_id}/#{third["deploy_id"]}/"
    assert_equal({ name => latest }, @w.edge.entries, "the hourly mend moved the edge")
    assert(@w.functions.async.any? { |_, payload| payload["clean_up"] == third["deploy_id"] })
    @w.journal.clear
    @w.run_teardown_worker
    assert_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(earlier)}/)
    assert @w.store.deploy(third["deploy_id"])["cleaned_up"]
  end

  # A look at the key value store that fails counts as one that found it
  # naming the files: they stay.
  def test_an_edge_that_cannot_be_read_keeps_a_shared_sites_previous_files
    static = { "stack" => "static_site" }
    first = @w.deploy!(manifest: static)
    app_id = first["app"]["app_id"]
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    earlier = "sites/#{app_id}/#{first["deploy_id"]}/"
    @w.deploy!(manifest: static, digest: World::OTHER_DIGEST)
    @w.edge.down = true
    third = @w.deploy!(manifest: static, digest: THIRD_DIGEST)
    assert_equal "succeeded", third["state"]
    refute_empty @w.sites.objects.keys.grep(/\A#{Regexp.escape(earlier)}/)
    refute @w.store.deploy(third["deploy_id"])["cleaned_up"]
    assert(@w.lines.any? { |line| line["event"] == "edge_list_failed" })
  end

  # A private site was never at the edge: its files two back go after one
  # settling time.
  def test_a_private_sites_previous_files_go_without_waiting_for_the_edge
    static = { "stack" => "static_site" }
    first = @w.deploy!(manifest: static)
    app_id = first["app"]["app_id"]
    @w.deploy!(manifest: static, digest: World::OTHER_DIGEST)
    third = @w.deploy!(manifest: static, digest: THIRD_DIGEST)
    assert @w.store.deploy(third["deploy_id"])["cleaned_up"]
    assert_empty @w.sites.objects.keys.grep(%r{\Asites/#{app_id}/#{first["deploy_id"]}/})
  end

  # --- The hourly sweep starts a stopped removal again --------------------

  def test_the_hourly_sweep_starts_again_a_removal_nobody_calls_for
    app_id = @w.deploy!["app"]["app_id"]
    status, = @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove", { "action_id" => World::ACTION })
    assert_equal 202, status
    @w.functions.async.clear # every attempt of the worker failed
    Hosting::Jobs.new(@w.deps).figures
    assert_empty @w.functions.async, "a removal younger than the worker's timeout is left to it"
    @w.time += Hosting::Remover::RESTART_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    @w.run_teardown_worker
    assert_equal "removed", @w.store.app(app_id)["state"]
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"]
  end

  def test_the_hourly_sweep_starts_again_a_waive_nobody_calls_for
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    restore_receipts = failing_receipts
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    restore_receipts.call
    assert_equal 202, waive(failed["grant_id"]).first
    @w.functions.async.clear
    @w.time += Hosting::Remover::RESTART_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
    assert_equal first["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
  end

  # One item's failure does not stop the sweep; the sweep then raises, so
  # the figures function's Errors alarm counts it.
  def test_a_failed_item_of_the_sweep_is_logged_and_raised_after_the_rest
    @w.deploy!
    _, started = started_deploy(digest: World::OTHER_DIGEST)
    @w.time += Hosting::Store::DEPLOY_STALE_SECONDS + 1
    store = @w.store
    original = store.method(:removing_apps)
    store.define_singleton_method(:removing_apps) { |*| raise "made-up scan failure" }
    assert_raises(RuntimeError) { Hosting::Jobs.new(@w.deps).sweep }
    assert_equal "failed", @w.store.deploy(started["deploy_id"])["state"], "the stale deploy was failed all the same"
    store.define_singleton_method(:removing_apps, original)
  end

  # Two Waives that read the grant at once start one worker.
  def test_two_waives_at_once_start_one_worker
    @w.deploy!
    restore_receipts = failing_receipts
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    restore_receipts.call
    grant = @w.store.grant(failed["grant_id"])
    remover = Hosting::Remover.new(@w.deps)
    2.times { remover.start_deploy_removal(grant) }
    assert_equal 1, @w.functions.async.count { |_, payload| payload["remove_deploy"] == failed["grant_id"] }
  end

  # --- Round 3: every change of what an app serves is one transaction -----

  def versions(app_id)
    @w.functions.functions["app-#{app_id}"][:versions]
  end

  def served_versions(name)
    @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => true })
    @w.journal.clear
    @w.visit("GET", "#{name}.apps.example", "/")
    @w.journal.select { |entry| entry.first == :invoke }.map { |entry| entry[2] }
  end

  # A redeploy whose receipt the hosting service signed, and whose cleanup
  # ran, may still be refused by the local API (FR-178), and the owner then
  # waives it: the version it replaced is still there, and serves again.
  def test_a_waive_after_a_receipt_refused_on_the_mac_puts_back_a_version_that_exists
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    assert @w.store.deploy(second["deploy_id"])["cleaned_up"], "its cleanup ran"
    assert_equal 202, waive(second["grant_id"]).first
    @w.run_teardown_worker
    assert_equal [200, "done"], waive(second["grant_id"]).then { |status, body| [status, body["removal"]["state"]] }
    assert_equal [first["deploy_id"], "1"], @w.store.app(app_id).values_at("live_deploy_id", "live_version")
    assert versions(app_id).key?("1")
    refute versions(app_id).key?("2")
    refute_nil @w.registry.image(app_id, World::DIGEST)
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    assert_equal ["1"], served_versions(first["app"]["name"])
  end

  # A live deploy whose replaced version a later cleanup deleted (A, B, C;
  # C waived puts B back; then B waived): nothing can be put back, so
  # nothing goes and B keeps serving.
  def test_a_waive_of_a_deploy_whose_replaced_version_is_gone_keeps_it
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    third = @w.deploy!(digest: THIRD_DIGEST)
    refute versions(app_id).key?("1"), "C's cleanup deleted A"
    waive(third["grant_id"])
    @w.run_teardown_worker
    assert_equal second["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
    status, body = waive(second["grant_id"])
    assert_equal [200, "deploy", "done"], [status, body["removal"]["scope"], body["removal"]["state"]]
    assert_equal [second["deploy_id"], "live"], @w.store.app(app_id).values_at("live_deploy_id", "state")
    assert versions(app_id).key?("2")
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    assert(@w.lines.any? { |line| line["event"] == "deploy_restore_unknown" && line["deploy_id"] == second["deploy_id"] })
  end

  # A Waive of the live deploy B has begun (its removal running) when a
  # Waive of A, the deploy B replaced, retires A. B's Waive asked again
  # answers its own removal as recorded, running, never done because
  # nothing could now be put back.
  def test_a_waive_already_begun_answers_its_removal_as_recorded
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal [202, "running"], waive(second["grant_id"]).then { |status, body| [status, body["removal"]["state"]] }
    @w.functions.async.clear
    waive(first["grant_id"])
    @w.run_teardown_worker
    assert @w.store.deploy(second["deploy_id"])["previous_retired"], "A's Waive retired it"
    assert_equal "running", @w.store.grant(second["grant_id"])["removal"]

    status, body = waive(second["grant_id"])
    assert_equal [202, "deploy", "running"], [status, body["removal"]["scope"], body["removal"]["state"]]
    refute(@w.lines.any? { |line| line["event"] == "deploy_restore_unknown" && line["deploy_id"] == second["deploy_id"] })
    assert_equal second["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
  end

  # The same race with the first request paused right after it read B's
  # grant (no removal yet): meanwhile a second request starts B's removal
  # and A's Waive retires the version B replaced. The first request then
  # decides from the grant and the deploy read together, as of one
  # moment, and answers B's removal as running, not done.
  def test_a_waive_paused_after_its_grant_read_answers_the_removal_begun_meanwhile
    first = @w.deploy!
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    store = @w.store
    grant = store.method(:grant)
    request = Fiber.new { waive(second["grant_id"]) }
    paused = false
    store.define_singleton_method(:grant) do |grant_id|
      read = grant.call(grant_id)
      if !paused && Fiber.current == request && grant_id == second["grant_id"]
        paused = true
        Fiber.yield(:paused)
      end
      read
    end
    assert_equal :paused, request.resume
    assert_equal 202, waive(second["grant_id"]).first
    @w.functions.async.clear
    waive(first["grant_id"])
    @w.run_teardown_worker
    assert @w.store.deploy(second["deploy_id"])["previous_retired"]
    status, body = request.resume
    store.define_singleton_method(:grant, grant)
    assert_equal [202, "running"], [status, body["removal"]["state"]]
  end

  # B's first Waive reads, from its snapshot, that A can be put back, and
  # pauses before it revokes B. A's Waive then retires A, and B's second
  # Waive answers done with B kept live. The first, resumed, must not
  # revoke B on its stale decision: its revocation is refused, it reads
  # again and agrees, done, with B still live and its grant not revoked.
  def test_a_waive_paused_after_its_decision_never_revokes_a_deploy_another_waive_kept
    first = @w.deploy!
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    store = @w.store
    snapshot = store.method(:waive_snapshot)
    request = Fiber.new { waive(second["grant_id"]) }
    paused = false
    store.define_singleton_method(:waive_snapshot) do |*args|
      read = snapshot.call(*args)
      if !paused && Fiber.current == request
        paused = true
        Fiber.yield(:paused)
      end
      read
    end
    assert_equal :paused, request.resume
    waive(first["grant_id"])
    @w.run_teardown_worker
    assert @w.store.deploy(second["deploy_id"])["previous_retired"]
    @w.functions.async.clear
    status, body = waive(second["grant_id"])
    assert_equal [200, "done"], [status, body["removal"]["state"]]
    status, body = request.resume
    store.define_singleton_method(:waive_snapshot, snapshot)
    assert_equal [200, "done"], [status, body["removal"]["state"]]
    assert_nil @w.store.grant(second["grant_id"])["revoked"]
    assert_equal ["live", second["deploy_id"]], @w.store.app(first["app"]["app_id"]).values_at("state", "live_deploy_id")
    assert_empty @w.functions.async
  end

  # A Waive that read its grant with no deploy, of an app that has been
  # live, while the grant's deploy starts before the revocation: the
  # revocation is refused, and the Waive goes on as for a grant with that
  # deploy, failing it, so it is never left queued under a revoked grant.
  def test_a_waive_that_read_no_deploy_fails_one_started_before_its_revocation
    @w.deploy!
    status, grant = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal 201, status
    @w.registry.push(grant["app"]["app_id"], World::OTHER_DIGEST, files: { "index.html" => "<h1>hi</h1>" })
    store = @w.store
    revoke = store.method(:revoke_grant)
    world = @w
    started = nil
    store.define_singleton_method(:revoke_grant) do |grant_id, **options|
      started ||= world.call("POST", "/v1/deploys", { "grant_id" => grant_id, "image_digest" => World::OTHER_DIGEST }).last
      revoke.call(grant_id, **options)
    end
    status, body = waive(grant["grant_id"])
    store.define_singleton_method(:revoke_grant, revoke)
    assert_equal [202, "deploy"], [status, body["removal"]["scope"]]
    assert @w.store.grant(grant["grant_id"])["revoked"]
    assert_equal %w[failed superseded], @w.store.deploy(started["deploy_id"]).then { |d| [d["state"], d.dig("failure", "code")] }
  end

  # The opposite order: a redeploy's start pauses after its image check,
  # and the Waive revokes the grant, still unbound, meanwhile. The start
  # then binds nothing and is refused, with no deploy queued for work
  # already waived.
  def test_a_start_paused_after_its_image_check_binds_nothing_once_the_grant_is_waived
    @w.deploy!
    status, grant = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal 201, status
    registry = @w.registry
    registry.push(grant["app"]["app_id"], World::OTHER_DIGEST, files: { "index.html" => "<h1>hi</h1>" })
    image = registry.method(:image)
    test = self
    waived = nil
    registry.define_singleton_method(:image) do |*args|
      waived ||= test.waive(grant["grant_id"])
      image.call(*args)
    end
    @w.functions.async.clear
    status, body = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::OTHER_DIGEST })
    registry.define_singleton_method(:image, image)
    assert_equal 202, waived.first
    assert_equal [409, "grant_superseded"], [status, body.dig("error", "code")]
    assert_nil @w.store.grant(grant["grant_id"])["deploy_id"]
    refute(@w.functions.async.any? { |name, _| name == "leverage-hosting-deploy" })
  end

  # A first deploy's start paused after its image check, while the
  # Waive of its grant takes the whole app (no version answers), binds
  # nothing: the binding checks the app's state and latest grant in the
  # same transaction, and the start is answered app_removed.
  def test_a_first_deploys_start_binds_nothing_once_its_waive_took_the_whole_app
    status, grant = @w.grant
    assert_equal 201, status
    registry = @w.registry
    registry.push(grant["app"]["app_id"], World::DIGEST, files: { "index.html" => "<h1>hi</h1>" })
    image = registry.method(:image)
    test = self
    waived = nil
    registry.define_singleton_method(:image) do |*args|
      waived ||= test.waive(grant["grant_id"])
      image.call(*args)
    end
    @w.functions.async.clear
    status, body = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    registry.define_singleton_method(:image, image)
    assert_equal [202, "app"], [waived.first, waived.last.dig("removal", "scope")]
    assert_includes %w[removing removed], @w.store.app(grant["app"]["app_id"])["state"]
    assert_equal [409, "app_removed"], [status, body.dig("error", "code")]
    assert_nil @w.store.grant(grant["grant_id"])["deploy_id"]
    refute(@w.functions.async.any? { |name, _| name == "leverage-hosting-deploy" })
  end

  # A start whose grant another grant replaced between its checks and its
  # binding binds nothing and is answered grant_superseded.
  def test_a_start_whose_grant_was_replaced_before_its_binding_binds_nothing
    @w.deploy!
    status, grant = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal 201, status
    registry = @w.registry
    registry.push(grant["app"]["app_id"], World::OTHER_DIGEST, files: { "index.html" => "<h1>hi</h1>" })
    image = registry.method(:image)
    w = @w
    replaced = nil
    registry.define_singleton_method(:image) do |*args|
      replaced ||= w.grant(digest: World::THIRD_DIGEST)
      image.call(*args)
    end
    @w.functions.async.clear
    status, body = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::OTHER_DIGEST })
    registry.define_singleton_method(:image, image)
    assert_equal 201, replaced.first
    assert_equal [409, "grant_superseded"], [status, body.dig("error", "code")]
    assert_nil @w.store.grant(grant["grant_id"])["deploy_id"]
    refute(@w.functions.async.any? { |name, _| name == "leverage-hosting-deploy" })
  end

  # A Waive whose revocation is refused every time, the app changing
  # under each choice, decides again a bounded number of times and is
  # then answered 503 with nothing revoked.
  def test_a_waive_whose_app_keeps_changing_under_its_choice_is_unavailable
    @w.deploy!
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    store = @w.store
    tries = 0
    store.define_singleton_method(:revoke_grant_as_read) do |*|
      tries += 1
      raise Hosting::ConditionFailed
    end
    status, body = waive(second["grant_id"])
    store.singleton_class.send(:remove_method, :revoke_grant_as_read)
    assert_equal [503, "unavailable"], [status, body.dig("error", "code")]
    assert_equal Hosting::Remover::DECIDE_TRIES, tries
    assert_nil @w.store.grant(second["grant_id"])["revoked"]
  end

  # A whole-app removal that begins after the Waive's first look at the
  # app, but before its snapshot: the snapshot's app is removing, though
  # it still names the live deploy whose replaced version is retired.
  # The Waive answers the app's removal, never done with the app
  # removing.
  def test_a_waive_that_finds_the_app_removing_in_its_snapshot_answers_the_removal
    first = @w.deploy!
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    waive(first["grant_id"])
    @w.run_teardown_worker
    assert @w.store.deploy(second["deploy_id"])["previous_retired"]
    store = @w.store
    snapshot = store.method(:waive_snapshot)
    deps = @w.deps
    app_id = first["app"]["app_id"]
    store.define_singleton_method(:waive_snapshot) do |*args|
      Hosting::Remover.new(deps).start(store.app(app_id))
      snapshot.call(*args)
    end
    status, body = waive(second["grant_id"])
    store.define_singleton_method(:waive_snapshot, snapshot)
    assert_equal [202, "running", "app"], [status, body["removal"]["state"], body["removal"]["scope"]]
    assert_equal "removing", body["app"]["state"]
  end

  # B's Waive revoked its grant and stopped before it recorded its removal
  # running. A's Waive then retires the version B replaced. B's Waive
  # asked again starts B's removal, which a revoked grant owes, rather
  # than answer done with nothing removed.
  def test_a_waive_that_stopped_after_revoking_is_started_when_asked_again
    first = @w.deploy!
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    store = @w.store
    update_grant = store.method(:update_grant)
    store.define_singleton_method(:update_grant) do |grant_id, set:, condition: {}|
      raise Interrupt, "made-up stop" if grant_id == second["grant_id"] && set["removal"] == "running"
      update_grant.call(grant_id, set: set, condition: condition)
    end
    assert_raises(Interrupt) { waive(second["grant_id"]) }
    store.define_singleton_method(:update_grant, update_grant)
    assert_equal [true, nil], @w.store.grant(second["grant_id"]).values_at("revoked", "removal")
    waive(first["grant_id"])
    @w.run_teardown_worker
    assert @w.store.deploy(second["deploy_id"])["previous_retired"]
    @w.functions.async.clear

    status, body = waive(second["grant_id"])
    assert_equal [202, "running"], [status, body["removal"]["state"]]
    assert_equal "running", @w.store.grant(second["grant_id"])["removal"]
    assert_includes @w.functions.async.map { |call| call[1] }, { "remove_deploy" => second["grant_id"] }
  end

  # The Waive's snapshot read meeting another transaction on the grant,
  # the deploy or the app (Busy) is answered 503 with Retry-After, not
  # 500, and changes nothing.
  def test_a_waive_whose_snapshot_meets_a_transaction_is_unavailable
    @w.deploy!
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    kv = @w.kv
    kv.define_singleton_method(:get_all) { |_reads| raise Hosting::Busy }
    status, body = waive(second["grant_id"])
    kv.singleton_class.send(:remove_method, :get_all)
    assert_equal [503, "unavailable"], [status, body.dig("error", "code")]
    assert_equal [nil, nil], @w.store.grant(second["grant_id"]).values_at("revoked", "removal")
  end

  # A live deploy written before previous_deploy_id was recorded, with the
  # version it replaced: unknown, so the whole app does not go and nothing
  # is deleted.
  def test_a_waive_of_an_older_record_without_the_replaced_deploy_removes_nothing
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    @w.store.update_deploy(second["deploy_id"], set: { "previous_deploy_id" => nil, "previous_recorded" => nil })
    status, body = waive(second["grant_id"])
    assert_equal [200, "deploy", "done", "live"], [status, body["removal"]["scope"], body["removal"]["state"], body["app"]["state"]]
    @w.run_teardown_worker
    assert_equal second["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
    assert versions(app_id).key?("1") && versions(app_id).key?("2")
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    assert_includes @w.database.databases.keys, "app_#{app_id}"
    assert(@w.lines.any? { |line| line["event"] == "deploy_restore_unknown" })
  end

  # The switch is one transaction: a failure in it leaves the route and the
  # app's record on A, and a visitor still reaches A. A Waive of B then
  # deletes only B.
  def test_a_switch_that_fails_leaves_the_route_and_the_app_on_the_earlier_version
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    name = first["app"]["name"]
    kv = @w.kv
    original = kv.method(:write_all)
    fired = 0
    kv.define_singleton_method(:write_all) do |writes, **options|
      if writes.any? { |write| write.dig(:set, "switched") }
        fired += 1
        raise "made-up DynamoDB failure"
      end
      original.call(writes, **options)
    end
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    kv.define_singleton_method(:write_all, original)
    assert_operator fired, :>=, 1, "the switch's transaction met the injected failure"
    assert_equal "failed", failed["state"]
    assert_equal "1", @w.store.name(name)["target"]
    assert_equal [first["deploy_id"], "1"], @w.store.app(app_id).values_at("live_deploy_id", "live_version")
    refute @w.store.deploy(failed["deploy_id"])["switched"]
    waive(failed["grant_id"])
    @w.run_teardown_worker
    assert versions(app_id).key?("1")
    refute versions(app_id).key?("2")
    assert_equal ["1"], served_versions(name)
  end

  # A Waive of a redeploy whose worker is still queued (the helper lost the
  # start's answer): the grant is revoked and the deploy failed, so the
  # worker, when it runs, does not switch; A stays live.
  def test_a_waived_queued_redeploy_never_goes_live
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    grant, started = started_deploy(digest: World::OTHER_DIGEST)
    assert_equal 202, waive(grant["grant_id"]).first
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal %w[failed superseded], [deploy["state"], deploy.dig("failure", "code")]
    assert_equal first["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
    assert_equal "1", @w.store.name(first["app"]["name"])["target"]
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(grant["grant_id"])["removal"]
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST)
  end

  # A revocation that lands after the worker's last fence is enforced by
  # the switch's own transaction.
  def test_the_switch_refuses_a_revoked_grant
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    grant, started = started_deploy(digest: World::OTHER_DIGEST)
    store = @w.store
    original = store.method(:switch!)
    store.define_singleton_method(:switch!) do |*args, **options|
      store.revoke_grant(grant["grant_id"])
      original.call(*args, **options)
    end
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    deploy = @w.store.deploy(started["deploy_id"])
    assert_equal ["failed", "superseded", nil], [deploy["state"], deploy.dig("failure", "code"), deploy["receipt"]]
    assert_equal first["deploy_id"], @w.store.app(app_id)["live_deploy_id"]
  end

  # One owner per image deletion: a second worker cannot take the mark, a
  # release by another owner does nothing, and a grant for the digest is
  # refused while the owner's deletion may still land, also after the
  # other worker's release, and after a deletion that raised, until the
  # mark expires.
  def test_an_image_deletion_has_one_owner
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    latest, live = @w.store.app(app_id).values_at("latest_grant_id", "live_deploy_id")
    @w.store.begin_image_delete(app_id, World::DIGEST, latest, "worker1", live_deploy_id: live)
    assert_raises(Hosting::ConditionFailed) { @w.store.begin_image_delete(app_id, World::DIGEST, latest, "worker2", live_deploy_id: live) }
    @w.store.end_image_delete(app_id, World::DIGEST, "worker2")
    assert_equal 503, @w.grant(digest: World::DIGEST).first
    @w.store.end_image_delete(app_id, World::DIGEST, "worker1")
    assert_equal 201, @w.grant(digest: World::DIGEST).first
  end

  def test_an_image_deletion_that_raised_holds_grants_until_its_mark_expires
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    @w.deploy!(digest: World::OTHER_DIGEST)
    @w.deploy!(digest: THIRD_DIGEST)
    @w.registry.push(app_id, World::DIGEST)
    @w.registry.define_singleton_method(:delete_image) { |*| raise "made-up ECR timeout" }
    assert_raises(RuntimeError) { Hosting::Images.delete_unused(@w.deps, app_id, World::DIGEST) }
    assert_equal 503, @w.grant(digest: World::DIGEST).first
    @w.time += Hosting::Store::IMAGE_DELETE_SECONDS + 1
    assert_equal 201, @w.grant(digest: World::DIGEST).first
  end

  # A removal that ends while a grant is making the repository: the
  # making lands after the removal's first delete, and the removal deletes
  # the repository once more; the grant is refused.
  def test_a_grant_never_leaves_a_repository_behind_a_removal
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    registry = @w.registry
    world = @w
    original_ensure = registry.method(:ensure_repository)
    original_delete = registry.method(:delete_repository)
    late = nil
    registry.define_singleton_method(:delete_repository) do |id|
      original_delete.call(id)
      if late
        landing = late
        late = nil
        landing.call # the grant's call lands after the removal's first delete
      end
    end
    registry.define_singleton_method(:ensure_repository) do |id|
      late = -> { original_ensure.call(id) }
      world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove", { "action_id" => World::ACTION })
      world.run_teardown_worker
    end
    status, body = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal [409, "app_removed"], [status, body.dig("error", "code")]
    assert_equal "removed", @w.store.app(app_id)["state"]
    refute registry.repositories[app_id], "the repository is deleted once more"
    assert_empty @w.store.repository_uses(app_id).reject { |use| Time.iso8601(use["until"]) <= @w.time }
  end

  # The grant's own write checks the account too: a lock that came after
  # the checks refuses it.
  def test_a_grant_is_refused_when_the_account_is_locked_meanwhile
    @w.deploy!
    registry = @w.registry
    world = @w
    original = registry.method(:ensure_repository)
    registry.define_singleton_method(:ensure_repository) do |id|
      world.admin_call("PUT", "/admin/v1/accounts/#{World::ACCOUNT}/state", { "state" => "disabled", "version" => 5 }, role: World::WORKER_ROLE)
      original.call(id)
    end
    status, body = @w.grant(digest: World::OTHER_DIGEST)
    assert_equal [403, "account_locked"], [status, body.dig("error", "code")]
  end

  # --- Round 4 ---------------------------------------------------------------

  def failing_health(app_id, *versions)
    @w.functions.handlers["app-#{app_id}"] = lambda do |payload, qualifier, _timeout|
      next JSON.generate(Hosting::AppEvents::MIGRATED) if payload == Hosting::AppEvents::MIGRATE
      JSON.generate({ "statusCode" => versions.include?(qualifier) ? 500 : 200, "body" => "" })
    end
  end

  # A Waive of a first deploy that never went live, the app's only
  # grant, chooses to remove the whole app; a newer grant issued, whose
  # deploy goes live, before the removal's mark makes it choose again,
  # and only the waived deploy's own goes. (A newer grant already there
  # when the Waive chooses keeps the app at once: third review of #299,
  # finding 1, database_invariants_test.rb.)
  def test_a_waive_of_a_first_deploy_never_takes_a_deploy_that_went_live_meanwhile
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    failing_health(app_id, "1")
    @w.registry.push(app_id, World::DIGEST)
    _, started = @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => World::DIGEST })
    Hosting::Deployer.new(@w.deps).run(started["deploy_id"])
    assert_equal "reserved", @w.store.app(app_id)["state"]
    @w.time += 1100
    later_grant = later = nil
    store = @w.store
    world = @w
    test = self
    original = store.method(:update_app)
    once = true
    store.define_singleton_method(:update_app) do |id, **options|
      if once && options.dig(:set, "state") == "removing"
        once = false
        # Issued and live between the choice and the mark.
        later_grant, later = test.started_deploy(digest: World::OTHER_DIGEST)
        Hosting::Deployer.new(world.deps).run(later["deploy_id"])
      end
      original.call(id, **options)
    end
    status, body = waive(grant["grant_id"])
    assert_equal [202, "deploy"], [status, body["removal"]["scope"]]
    app = @w.store.app(app_id)
    assert_equal ["live", later["deploy_id"]], app.values_at("state", "live_deploy_id")
    assert_equal later_grant["grant_id"], app["latest_grant_id"]
    assert_includes @w.database.databases.keys, "app_#{app_id}"
    @w.run_teardown_worker
    assert_equal "live", @w.store.app(app_id)["state"]
    assert versions(app_id).key?("2")
  end

  # The switch records what it replaced from the app as it is when it
  # switches: C read B as live, then a Waive of B put A back, so C's
  # switch reads again and records A, and a Waive of C puts back A, whose
  # version exists, not B, which is gone.
  def test_a_switch_records_what_it_replaced_when_it_switches
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    _, third = started_deploy(digest: THIRD_DIGEST)
    store = @w.store
    world = @w
    original = store.method(:switch!)
    once = true
    store.define_singleton_method(:switch!) do |*args, **options|
      if once
        once = false
        world.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove",
                   { "action_id" => World::ACTION, "grant_id" => second["grant_id"] })
        world.run_teardown_worker
      end
      original.call(*args, **options)
    end
    Hosting::Deployer.new(@w.deps).run(third["deploy_id"])
    deploy = @w.store.deploy(third["deploy_id"])
    assert_equal ["succeeded", first["deploy_id"], "1"], deploy.values_at("state", "previous_deploy_id", "previous_version")
    refute versions(app_id).key?("2"), "the Waive deleted B"
    waive(third["grant_id"])
    @w.run_teardown_worker
    assert_equal [first["deploy_id"], "1"], @w.store.app(app_id).values_at("live_deploy_id", "live_version")
    assert_equal ["1"], served_versions(first["app"]["name"])
  end

  # A, then B, then A's digest again, failing before its switch: a Waive
  # of that attempt keeps A's image, which B would put back on its own
  # Waive.
  def test_a_waive_keeps_the_image_of_the_version_the_live_one_would_put_back
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    failing_health(app_id, "3")
    again = @w.deploy!
    assert_equal "failed", again["state"]
    waive(again["grant_id"])
    @w.run_teardown_worker
    refute_nil @w.registry.image(app_id, World::DIGEST), "B's rollback image stays"
    failing_health(app_id)
    waive(second["grant_id"])
    @w.run_teardown_worker
    assert_equal [first["deploy_id"], World::DIGEST], @w.store.app(app_id).values_at("live_deploy_id", "live_digest")
    refute_nil @w.registry.image(app_id, World::DIGEST)
    assert versions(app_id).key?("1")
  end

  # Another deletion of the image holds its mark: the Waive's removal is
  # not done, and the sweep finishes it once the mark has gone.
  def test_a_waive_is_not_done_while_another_deletion_of_its_image_may_land
    first = @w.deploy!
    app_id = first["app"]["app_id"]
    failing_health(app_id, "2")
    failed = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "failed", failed["state"]
    app = @w.store.app(app_id)
    @w.store.begin_image_delete(app_id, World::OTHER_DIGEST, app["latest_grant_id"], "other", live_deploy_id: app["live_deploy_id"])
    waive(failed["grant_id"])
    assert_raises(Hosting::RemovalUnfinished) { @w.run_teardown_worker }
    assert_equal "running", @w.store.grant(failed["grant_id"])["removal"]
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST)
    @w.functions.async.clear
    @w.time += Hosting::Store::IMAGE_DELETE_SECONDS + 1
    Hosting::Jobs.new(@w.deps).figures
    @w.run_teardown_worker
    assert_equal "done", @w.store.grant(failed["grant_id"])["removal"]
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST)
  end

  # A push grant ends its repository use with an update (the control
  # role may not delete items), and a removal does not wait for it.
  def test_a_grant_ends_its_repository_use_without_a_delete
    _, grant = @w.grant
    app_id = grant["app"]["app_id"]
    uses = @w.store.repository_uses(app_id)
    assert_equal 1, uses.length
    assert_operator Time.iso8601(uses.first["until"]), :<=, @w.time
    assert uses.first["ttl"]
  end
end
