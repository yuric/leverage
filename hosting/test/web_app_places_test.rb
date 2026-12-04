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
  LostAnswer = Class.new(StandardError)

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

  def app_id
    @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, World::TASK)["app_id"]
  end

  def remove!
    @w.call("POST", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/remove", { "action_id" => World::ACTION })
  end

  # Review finding 1: the removal's last write lands, its answer is lost,
  # and the run is tried again. The app's state, its mark and both counts
  # change in that one write, so the places come back exactly once.
  def test_a_removal_whose_last_answer_was_lost_gives_each_place_back_once
    @w.deploy!
    kv = @w.kv
    lost = false
    original_update = kv.method(:update)
    original_write_all = kv.method(:write_all)
    removed = ->(set) { set.is_a?(Hash) && set["state"] == "removed" }
    # A write on its own, or a whole transaction (whose fake applies its
    # updates through update, which is then not a write of its own).
    in_transaction = false
    kv.define_singleton_method(:update) do |table, key, **options|
      result = original_update.call(table, key, **options)
      if !lost && !in_transaction && key["sk"] == "APP" && removed.call(options[:set])
        lost = true
        raise LostAnswer, "made-up lost answer"
      end
      result
    end
    kv.define_singleton_method(:write_all) do |writes, **options|
      in_transaction = true
      begin
        original_write_all.call(writes, **options)
      ensure
        in_transaction = false
      end
      if !lost && writes.any? { |write| write[:key].to_h["sk"] == "APP" && removed.call(write[:set]) }
        lost = true
        raise LostAnswer, "made-up lost answer"
      end
      nil
    end
    remove!
    assert_raises(LostAnswer) { @w.run_teardown_worker }
    assert lost
    assert_equal "removed", @w.store.app(app_id)["state"]
    Hosting::Remover.new(@w.deps).run(app_id)
    assert_equal [0, 0], [promised, @w.store.account(World::ACCOUNT)["places"]]
  end

  # Review finding 6: grants of two accounts meet on the count's item;
  # a conflict is tried again, and two places take two apps.
  def test_grants_of_two_accounts_that_meet_on_the_count_both_get_a_place
    @w.deps.config.web_app_places = 2
    @w.accounts.limits[World::OTHER_ACCOUNT] = 10
    busy_times(2)
    assert_equal 201, @w.grant.first
    assert_equal 201, @w.grant(token: World::OTHER_TOKEN, task: OTHER_TASK).first
    assert_equal 2, promised
  end

  # A conflict that lasts is answered 503 unavailable, with nothing made.
  def test_a_count_that_stays_busy_is_answered_unavailable
    busy_times(100)
    status, body = @w.grant
    assert_equal [503, "unavailable"], [status, body["error"]["code"]]
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, World::TASK)
    assert_equal 0, promised
  end

  def busy_times(count)
    kv = @w.kv
    original = kv.method(:write_all)
    left = count
    kv.define_singleton_method(:write_all) do |writes, **options|
      if left.positive? && writes.any? { |write| write[:key] == Hosting::Store::WEB_APP_PLACES }
        left -= 1
        raise Hosting::Busy
      end
      original.call(writes, **options)
    end
  end

  # Review finding 4: a first grant whose repository could not be made
  # leaves a reserved app with no grant. Once the grant call has certainly
  # ended, the hourly figures give its web app place back; a later grant
  # for the same task takes one again, only while one is free.
  def test_a_first_grant_that_never_completed_gives_its_place_back
    registry = @w.registry
    registry.define_singleton_method(:ensure_repository) { |_app_id| raise "made-up registry failure" }
    assert_equal 500, @w.grant.first
    assert_equal 1, promised
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 0, promised
    assert_equal false, @w.store.app(app_id)["web_place"]
    registry.singleton_class.remove_method(:ensure_repository)

    assert_equal 201, @w.grant(task: OTHER_TASK).first
    status, body = @w.grant
    assert_equal [403, "web_app_places_full"], [status, body["error"]["code"]]
    @w.deps.config.web_app_places = 2
    assert_equal 201, @w.grant.first
    assert_equal [2, true], [promised, @w.store.app(app_id)["web_place"]]
  end

  # A grant that completed meanwhile keeps its place: the release is
  # conditional on the app still having no grant.
  def test_a_reservation_a_grant_completed_is_never_given_back
    assert_equal 201, @w.grant.first
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
  end

  # Review of #268, finding 2: the first grant completes after the hourly
  # mend read the apps and before its release is written. The release's
  # condition names the grant's absence, so it is refused and the place
  # stays with the granted app.
  def test_a_grant_completing_between_the_scan_and_the_release_keeps_its_place
    registry = @w.registry
    registry.define_singleton_method(:ensure_repository) { |_app_id| raise "made-up registry failure" }
    assert_equal 500, @w.grant.first
    registry.singleton_class.remove_method(:ensure_repository)
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    kv = @w.kv
    world = @w
    original_scan = kv.method(:scan)
    granted = nil
    kv.define_singleton_method(:scan) do |table|
      snapshot = original_scan.call(table)
      granted ||= world.grant.first if table == :records
      snapshot
    end
    @w.store.reconcile_web_places(@w.time)
    assert_equal 201, granted
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
    refute_nil @w.store.app(app_id)["latest_grant_id"]
  end

  # Review of #268, finding 7: two retries of a released app's grant read
  # it at once, and the first takes the last place. The second's write is
  # refused, but its app now holds the place, so it goes on.
  def test_two_retries_racing_for_the_last_place_both_go_on
    registry = @w.registry
    registry.define_singleton_method(:ensure_repository) { |_app_id| raise "made-up registry failure" }
    @w.grant
    registry.singleton_class.remove_method(:ensure_repository)
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    @w.store.reconcile_web_places(@w.time)
    stale = @w.store.app(app_id)
    assert_equal [false, 0], [stale["web_place"], promised]
    assert_equal :taken, @w.store.take_web_place(stale, 1)
    assert_equal :taken, @w.store.take_web_place(stale, 1), "the second retry finds its app holding the place"
    assert_equal 1, promised
  end

  # Review of #268, finding 3: until the count exists, admission fails
  # closed with 503 unavailable; the hourly figures make it from the app
  # records, and the grant then goes through.
  def test_the_first_grant_before_the_count_exists_is_answered_unavailable
    @w.kv.delete(:records, Hosting::Store::WEB_APP_PLACES)
    status, body = @w.grant
    assert_equal [503, "unavailable"], [status, body["error"]["code"]]
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, World::TASK)
    assert_nil @w.kv.get(:records, Hosting::Store::WEB_APP_PLACES)
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 0, promised
    refute_nil @w.kv.get(:records, Hosting::Store::WEB_APP_PLACES)
    assert_equal 201, @w.grant.first
    assert_equal 1, promised
  end

  # A removal that finishes while the count is absent keeps its mark, so
  # the count made from the marks includes it, and the same mend gives
  # it back.
  def test_a_removal_while_the_count_is_absent_is_given_back_once_it_exists
    @w.deploy!
    @w.kv.delete(:records, Hosting::Store::WEB_APP_PLACES)
    remove!
    @w.run_teardown_worker
    assert_equal ["removed", true], @w.store.app(app_id).values_at("state", "web_place")
    assert_equal 0, @w.store.account(World::ACCOUNT)["places"]
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [0, false], [promised, @w.store.app(app_id)["web_place"]]
    assert_equal 201, @w.grant(task: OTHER_TASK).first
  end

  # Review finding 3: a web app made by a build that kept no count (an
  # upgrade, or a rollback) holds a place all the same, and the hourly
  # figures count it.
  def test_an_absent_count_with_a_live_web_app_is_rebuilt
    @w.deploy!
    @w.kv.delete(:records, Hosting::Store::WEB_APP_PLACES)
    @w.store.update_app(app_id, remove: ["web_place"])
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
    status, body = @w.grant(task: OTHER_TASK)
    assert_equal [403, "web_app_places_full"], [status, body["error"]["code"]]
  end

  # A counted app that an older build removed left the count full; the
  # hourly figures give its place back.
  def test_a_full_count_with_no_web_app_left_is_rebuilt
    @w.deploy!
    @w.store.update_app(app_id, set: { "state" => "removed" })
    assert_equal 1, promised
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [0, false], [promised, @w.store.app(app_id)["web_place"]]
    assert_equal 201, @w.grant(task: OTHER_TASK).first
  end

  # Review finding 7: each refusal is a log line of its own, which a
  # metric filter and an alarm read (infra/hosted-apps/alarms.yaml).
  def test_a_refusal_is_logged
    @w.grant
    @w.grant(task: OTHER_TASK)
    assert_includes @w.lines, { "event" => "web_app_places_full", "places" => 1 }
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
