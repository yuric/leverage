require_relative "test_helper"

# Each web app reserves Deployer::RESERVED_CONCURRENCY of the account's
# Lambda quota for as long as it exists. The service counts the web apps it
# has promised a place in the same write that makes the app, against the
# places its configuration allows, and refuses a new web app with 403
# web_app_places_full when none is left, rather than failing its deploy at
# the function step (hosting-api.md, "Request a push grant"; infra
# README, "Web app places").
class WebAppPlacesTest < Minitest::Test
  OTHER_TASK = "00000000-0000-4000-8000-000000000402".freeze
  THIRD_TASK = "00000000-0000-4000-8000-000000000502".freeze
  STATIC = { "stack" => "static_site" }.freeze

  def setup
    @w = World.new
    @w.accounts.limits[World::ACCOUNT] = 10
    @w.deps.config.web_app_places = 1
  end

  def promised
    @w.store.web_app_places_taken
  end

  def test_a_new_web_app_past_the_places_is_refused_with_nothing_made
    status, = @w.grant
    assert_equal 201, status
    names = @w.kv.scan(:names).size
    places = @w.store.account(World::ACCOUNT)["places"]

    status, body = @w.grant(task: OTHER_TASK)
    assert_equal [403, "web_app_places_full"], [status, body["error"]["code"]]
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, OTHER_TASK)
    assert_equal names, @w.kv.scan(:names).size, "no name was claimed"
    assert_equal places, @w.store.account(World::ACCOUNT)["places"], "no account place was taken"
    assert_equal 1, promised
  end

  def test_a_static_site_needs_no_web_app_place
    @w.grant
    status, = @w.grant(task: OTHER_TASK, manifest: STATIC)
    assert_equal 201, status
    assert_equal 1, promised
  end

  def test_a_redeploy_of_a_web_app_takes_no_second_place
    first = @w.deploy!
    assert_equal "succeeded", first["state"]
    second = @w.deploy!(digest: World::OTHER_DIGEST)
    assert_equal "succeeded", second["state"]
    assert_equal 1, promised
  end

  def test_a_removed_web_app_gives_its_place_back
    @w.deploy!
    @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove", { "action_id" => World::ACTION })
    @w.run_teardown_worker
    assert_equal 0, promised
    status, = @w.grant(task: OTHER_TASK)
    assert_equal 201, status
    # A second run of the removal gives nothing back twice.
    Hosting::Remover.new(@w.deps).run(@w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, World::TASK)["app_id"])
    assert_equal 1, promised
  end

  def test_no_places_configured_refuses_every_new_web_app
    @w.deps.config.web_app_places = 0
    status, body = @w.grant
    assert_equal [403, "web_app_places_full"], [status, body["error"]["code"]]
    status, = @w.grant(task: THIRD_TASK, manifest: STATIC)
    assert_equal 201, status
  end

  # The places are what the quota leaves once Lambda's 100 unreserved and
  # the service's own reservations are taken, in whole web apps; with no
  # quota configured there are none.
  def test_the_places_come_from_the_quota_and_the_services_reservations
    env = { "LAMBDA_CONCURRENCY_QUOTA" => "1000", "ROUTER_CONCURRENCY" => "50", "CONTROL_CONCURRENCY" => "10" }
    assert_equal 420, Hosting::Config.from_env(env).web_app_places
    assert_equal 1020, Hosting::Config.from_env(env.merge("LAMBDA_CONCURRENCY_QUOTA" => "2200")).web_app_places
    assert_equal 0, Hosting::Config.from_env(env.merge("LAMBDA_CONCURRENCY_QUOTA" => "10")).web_app_places
    assert_equal 0, Hosting::Config.from_env(env.merge("LAMBDA_CONCURRENCY_QUOTA" => "161")).web_app_places
    assert_equal 0, Hosting::Config.from_env(env.except("LAMBDA_CONCURRENCY_QUOTA")).web_app_places
  end
end
