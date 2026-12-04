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
    kv.define_singleton_method(:scan) do |table, **options|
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

  # --- Review of #268, second round ---------------------------------------

  def counter
    @w.kv.get(:records, Hosting::Store::WEB_APP_PLACES)
  end

  def refusal(response)
    [response[0], response[1].dig("error", "code")]
  end

  # A service upgraded from a build that kept no count: one live web app,
  # no mark and no count item.
  def legacy_live_app!
    @w.deploy!
    @w.kv.delete(:records, Hosting::Store::WEB_APP_PLACES)
    @w.store.update_app(app_id, remove: ["web_place"])
  end

  # A first grant that never completed: a reserved web app with no grant.
  def failed_first_grant!
    registry = @w.registry
    registry.define_singleton_method(:ensure_repository) { |_app_id| raise "made-up registry failure" }
    assert_equal 500, @w.grant.first
    registry.singleton_class.remove_method(:ensure_repository)
  end

  # The same, made by a build that kept no count: no mark, and no place in
  # the count.
  def legacy_abandoned_reservation!
    failed_first_grant!
    @w.store.update_app(app_id, remove: ["web_place"])
    @w.kv.update(:records, Hosting::Store::WEB_APP_PLACES, add: { "places" => -1 })
  end

  # Earlier #3: a grant that arrives after the count item is made and
  # before the legacy apps are counted is answered 503, with nothing made;
  # the item is then written with every legacy app counted and marked
  # initialized, and the last place is refused.
  def test_a_grant_between_the_counts_creation_and_the_legacy_count_is_unavailable
    legacy_live_app!
    kv = @w.kv
    world = @w
    original_put = kv.method(:put)
    between = nil
    kv.define_singleton_method(:put) do |table, item, **options|
      result = original_put.call(table, item, **options)
      between = world.grant(task: OTHER_TASK) if between.nil? && table == :records && item["pk"] == "WEB_APP_PLACES"
      result
    end
    Hosting::Jobs.new(@w.deps).figures
    refute_nil between, "the count item was made by a put"
    assert_equal [503, "unavailable"], refusal(between)
    assert_nil @w.store.app_for_task(World::ACCOUNT, World::WORKSPACE, OTHER_TASK)
    assert_equal [1, true], counter.values_at("places", "initialized")
    assert_equal [403, "web_app_places_full"], refusal(@w.grant(task: OTHER_TASK))
  end

  # Earlier #3 and the provisioning finding: an initialization stopped by
  # a transaction conflict leaves admission closed and makes the figures
  # invocation fail; the next run resumes it, and a run after that changes
  # nothing.
  def test_an_initialization_stopped_by_a_conflict_fails_loudly_and_resumes
    legacy_live_app!
    kv = @w.kv
    original = kv.method(:write_all)
    busy = true
    kv.define_singleton_method(:write_all) do |writes, **options|
      raise Hosting::Busy if busy && writes.any? { |write| write[:key].to_h["sk"] == "APP" }
      original.call(writes, **options)
    end
    assert_raises(RuntimeError) { Hosting::Jobs.new(@w.deps).figures }
    assert_includes @w.lines.map { |line| line["event"] }, "web_places_reconcile_failed"
    busy = false
    refute_equal true, counter.to_h["initialized"]
    assert_equal [503, "unavailable"], refusal(@w.grant(task: OTHER_TASK))
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true], counter.values_at("places", "initialized")
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true], counter.values_at("places", "initialized")
    assert_equal true, @w.store.app(app_id)["web_place"]
  end

  # Two initializations at once (the provisioning's invoke and the hourly
  # run): one holds the initialization, the other is refused as busy
  # without writing a mark, and the app is counted once.
  def test_two_initializations_at_once_count_each_app_once
    legacy_live_app!
    kv = @w.kv
    store = @w.store
    world = @w
    original = kv.method(:write_all)
    other = nil
    kv.define_singleton_method(:write_all) do |writes, **options|
      if other.nil?
        other = begin
          store.reconcile_web_places(world.time)
        rescue Hosting::Busy => e
          e
        end
      end
      original.call(writes, **options)
    end
    Hosting::Jobs.new(@w.deps).figures
    assert_kind_of Hosting::Busy, other, "the second initialization waits for the first"
    assert_equal [1, true], counter.values_at("places", "initialized")
  end

  # The provisioning finding: a count item that could not be written makes
  # the figures invocation fail, so the operator's check sees it.
  def test_figures_fail_when_the_count_could_not_be_written
    @w.kv.delete(:records, Hosting::Store::WEB_APP_PLACES)
    kv = @w.kv
    original_put = kv.method(:put)
    kv.define_singleton_method(:put) do |table, item, **options|
      raise "made-up write failure" if table == :records && item["pk"] == "WEB_APP_PLACES"
      original_put.call(table, item, **options)
    end
    assert_raises(RuntimeError) { Hosting::Jobs.new(@w.deps).figures }
  end

  # A count item with no initialized mark (an earlier build of this
  # change made it) keeps admission closed until it is initialized.
  def test_a_count_without_the_initialized_mark_keeps_admission_closed
    @w.kv.put(:records, Hosting::Store::WEB_APP_PLACES.merge("places" => 0))
    assert_equal [503, "unavailable"], refusal(@w.grant)
    Hosting::Jobs.new(@w.deps).figures
    assert_equal true, counter["initialized"]
    assert_equal 201, @w.grant.first
  end

  # Earlier #5, before the mend: a legacy reservation whose first grant
  # never completed holds no place, so its retry takes one under the
  # places like a new app's.
  def test_a_legacy_abandoned_reservation_retried_before_the_mend_is_capped
    legacy_abandoned_reservation!
    assert_equal 0, promised
    assert_equal 201, @w.grant(task: OTHER_TASK).first
    assert_equal [403, "web_app_places_full"], refusal(@w.grant)
    assert_equal 1, promised
  end

  # Earlier #5, after the mend: the reservation is recorded as released
  # without lowering a count it never raised, and its retry is capped.
  def test_a_legacy_abandoned_reservation_is_released_without_lowering_the_count
    legacy_abandoned_reservation!
    assert_equal 201, @w.grant(task: OTHER_TASK).first
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, false], [promised, @w.store.app(app_id)["web_place"]]
    assert_equal [403, "web_app_places_full"], refusal(@w.grant)
  end

  # Earlier #6: release, then a build without the count grants and
  # deploys the app (a rollback), then this build again (an upgrade): the
  # mend marks and counts the live app, so no other app takes its place.
  def test_a_live_app_marked_released_by_a_rollback_is_counted_again
    failed_first_grant!
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [0, false], [promised, @w.store.app(app_id)["web_place"]]
    # The rollback's build grants and deploys, with no mark and no count.
    @w.store.update_app(app_id, set: { "latest_grant_id" => "made-up-grant", "state" => "live", "live_version" => "1" })
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
    assert_equal [403, "web_app_places_full"], refusal(@w.grant(task: OTHER_TASK))
  end

  # #269: an app whose route was withdrawn after it had been live goes
  # back to reserved with its grant; its function and database remain, so
  # it keeps its place until its removal ends.
  def test_a_withdrawn_app_that_was_live_before_keeps_its_place
    @w.deploy!
    @w.deploy!(digest: World::OTHER_DIGEST)
    app = @w.store.app(app_id)
    @w.store.withdraw_route!(app, @w.store.deploy(app["live_deploy_id"]))
    assert_equal ["reserved", true], @w.store.app(app_id).values_at("state", Hosting::Store::LIVE_BEFORE)
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
    assert_equal [403, "web_app_places_full"], refusal(@w.grant(task: OTHER_TASK))
    remove!
    @w.run_teardown_worker
    assert_equal ["removed", 0], [@w.store.app(app_id)["state"], promised]
  end

  # The false 403 finding: a new web app's write is refused because the
  # count was not initialized, and the initialization finishes, with room,
  # before the refusal is classified. The claim is tried again.
  def test_a_grant_refused_during_initialization_is_tried_again_when_room_shows
    legacy_live_app!
    @w.deps.config.web_app_places = 2
    initialize_after_the_first_refusal!
    assert_equal 201, @w.grant(task: OTHER_TASK).first
    assert_equal 2, promised
  end

  # The same for a released app's retry, which takes its place back.
  def test_a_reclaim_refused_during_initialization_is_tried_again_when_room_shows
    failed_first_grant!
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal false, @w.store.app(app_id)["web_place"]
    @w.kv.delete(:records, Hosting::Store::WEB_APP_PLACES)
    initialize_after_the_first_refusal!
    assert_equal 201, @w.grant.first
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
  end

  # --- Review of #268, third round ------------------------------------------

  # Finding 2: initialization A counts a removing app; its removal ends
  # (keeping its mark while the count is not initialized); a second
  # initialization B begins and stops before its own final write; then A
  # publishes. B may not have changed the app's mark meanwhile, so the
  # count and the marks agree, and the next mend gives the place back.
  def test_a_second_initialization_never_changes_a_mark_the_first_has_counted
    legacy_live_app!
    remove!
    kv = @w.kv
    store = @w.store
    world = @w
    original_put = kv.method(:put)
    original_update = kv.method(:update)
    state = { interleaved: false, in_b: false }
    finishing = lambda do |key, fields|
      key.to_h["pk"] == "WEB_APP_PLACES" && fields.to_h["initialized"] == true
    end
    interleave = lambda do
      state[:interleaved] = true
      world.run_teardown_worker
      state[:in_b] = true
      begin
        store.reconcile_web_places(world.time)
      rescue StandardError
        nil
      ensure
        state[:in_b] = false
      end
    end
    kv.define_singleton_method(:put) do |table, item, **options|
      if finishing.call(item, item)
        raise "made-up stall of the second initialization" if state[:in_b]
        interleave.call unless state[:interleaved]
      end
      original_put.call(table, item, **options)
    end
    kv.define_singleton_method(:update) do |table, key, **options|
      if finishing.call(key, options[:set])
        raise "made-up stall of the second initialization" if state[:in_b]
        interleave.call unless state[:interleaved]
      end
      original_update.call(table, key, **options)
    end
    store.reconcile_web_places(@w.time)
    assert state[:interleaved]
    assert_equal "removed", @w.store.app(app_id)["state"]
    store.reconcile_web_places(@w.time)
    assert_equal [0, false], [promised, @w.store.app(app_id)["web_place"]], "the removed app's place comes back"
    assert_equal 201, @w.grant(task: OTHER_TASK).first
  end

  # Finding 2, the backstop: a count that differs from its marks (however
  # it came to) is found by the hourly recount, logged for the alarm and
  # repaired.
  def test_the_hourly_recount_repairs_a_count_that_differs_from_the_marks
    @w.deploy!
    @w.kv.update(:records, Hosting::Store::WEB_APP_PLACES, add: { "places" => 3 })
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 1, promised
    line = @w.lines.find { |entry| entry["event"] == "web_places_count_mismatch" }
    assert_equal [4, 1], line.values_at("counted", "recounted")
  end

  # Finding 3: a rollback to a build that ignored the count makes and
  # deploys a web app with no mark and no place counted; the upgrade
  # again must not trust the count that build left. Admission stays
  # closed until a recount under the new build has finished.
  def test_an_upgrade_after_a_build_that_ignored_the_count_recounts_before_admitting
    @w.deploy!
    @w.store.update_app(app_id, remove: ["web_place"])
    @w.kv.update(:records, Hosting::Store::WEB_APP_PLACES, add: { "places" => -1 })
    # The upgrade: every function starts again with the new release.
    @w.deps.store = Hosting::Store.new(@w.kv, edge: @w.edge, log: ->(line) { @w.lines << line }, clock: -> { @w.time },
                                              build: "made-up-build-2")
    @w.instance_variable_set(:@control, nil)
    assert_equal [503, "unavailable"], refusal(@w.grant(task: OTHER_TASK)), "admission is closed after the upgrade"
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true, "made-up-build-2"], counter.values_at("places", "initialized", "build")
    assert_equal [403, "web_app_places_full"], refusal(@w.grant(task: OTHER_TASK))
  end

  # Finding 3: the hourly figures, which the provisioning step invokes,
  # fail while a repair of a mark was skipped because it met another
  # transaction, so the operator's check cannot pass.
  def test_figures_fail_while_a_repair_of_a_mark_was_skipped_as_busy
    @w.deploy!
    @w.store.update_app(app_id, remove: ["web_place"])
    @w.kv.update(:records, Hosting::Store::WEB_APP_PLACES, add: { "places" => -1 })
    kv = @w.kv
    original = kv.method(:write_all)
    busy = true
    kv.define_singleton_method(:write_all) do |writes, **options|
      raise Hosting::Busy if busy && writes.any? { |write| write[:key].to_h["sk"] == "APP" }
      original.call(writes, **options)
    end
    assert_raises(RuntimeError) { Hosting::Jobs.new(@w.deps).figures }
    busy = false
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
  end

  # Finding 5: a retry refused while the count was not initialized reads
  # its app as released; another retry of the same app then takes the
  # sole place once the count is initialized, before the first reads the
  # count. The refusal is classified from one read of both, so the first
  # never answers full for a place its own app holds.
  def test_a_refused_claim_is_classified_from_one_read_of_the_app_and_the_count
    failed_first_grant!
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    stale = @w.store.app(app_id)
    assert_equal false, stale["web_place"]
    @w.kv.update(:records, Hosting::Store::WEB_APP_PLACES, set: { "initialized" => false })
    kv = @w.kv
    store = @w.store
    world = @w
    refused = false
    interleaved = false
    interleave = lambda do
      next if !refused || interleaved
      interleaved = true
      kv.update(:records, Hosting::Store::WEB_APP_PLACES, set: { "initialized" => true })
      store.take_web_place(stale, 1)
    end
    original_write_all = kv.method(:write_all)
    kv.define_singleton_method(:write_all) do |writes, **options|
      original_write_all.call(writes, **options)
    rescue Hosting::ConditionFailed
      refused = true if writes.any? { |write| write[:key] == Hosting::Store::WEB_APP_PLACES }
      raise
    end
    original_get = kv.method(:get)
    kv.define_singleton_method(:get) do |table, key|
      interleave.call if key == Hosting::Store::WEB_APP_PLACES
      original_get.call(table, key)
    end
    if kv.respond_to?(:get_all)
      original_get_all = kv.method(:get_all)
      kv.define_singleton_method(:get_all) do |reads|
        interleave.call
        original_get_all.call(reads)
      end
    end
    outcome = store.take_web_place(stale, 1)
    assert interleaved
    assert_includes %i[taken uncounted], outcome, "never full for a place its own app holds"
    assert_equal [1, true], [promised, @w.store.app(app_id)["web_place"]]
  end

  # Finding 6: an abandoned reservation that already gave its place back
  # is not counted again while its removal runs.
  def test_removing_an_abandoned_reservation_takes_no_place_again
    failed_first_grant!
    @w.time += Hosting::Store::ABANDONED_AFTER + 1
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [0, false], [promised, @w.store.app(app_id)["web_place"]]
    remove!
    assert_equal "removing", @w.store.app(app_id)["state"]
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [0, false], [promised, @w.store.app(app_id)["web_place"]]
    assert_equal 201, @w.grant(task: OTHER_TASK).first
    @w.run_teardown_worker
    assert_equal ["removed", 1], [@w.store.app(app_id)["state"], promised]
  end

  # --- Review of #291 -----------------------------------------------------

  CONTROL = "leverage-hosting-control".freeze

  # The service's stores follow the control function's revision, as
  # handlers.rb builds them.
  def follow_the_control_functions_revision(revision)
    control = { versions: {}, next: 1, revision: revision }
    @w.functions.functions[CONTROL] = control
    generation = Hosting::Generation.new(functions: @w.functions, function_name: CONTROL)
    @w.deps.store = Hosting::Store.new(@w.kv, edge: @w.edge, log: ->(line) { @w.lines << line }, clock: -> { @w.time },
                                              build: generation)
    @w.instance_variable_set(:@control, nil)
    control
  end

  # Finding 6: the count was recounted under release A's deployment. A
  # rollback to a release that ignored the count made a web app it never
  # counted, and A's artifact was then deployed again: the artifact is
  # the same, the deployment is not. Admission stays closed until the
  # count is recounted under this deployment.
  def test_a_deploy_of_an_earlier_artifact_again_recounts_before_admitting
    @w.deps.config.web_app_places = 2
    control = follow_the_control_functions_revision("rev-a-1")
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [0, true, "rev-a-1"], counter.values_at("places", "initialized", "build")
    assert_equal 201, @w.grant.first
    # Made by the release that ignored the count: no mark, nothing counted.
    @w.store.update_app(app_id, remove: ["web_place"])
    @w.kv.update(:records, Hosting::Store::WEB_APP_PLACES, add: { "places" => -1 })
    control[:revision] = "rev-o" # the rollback
    control[:revision] = "rev-a-2" # A's artifact again
    assert_equal [503, "unavailable"], refusal(@w.grant(task: OTHER_TASK)), "admission is closed after the deploy"
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true, "rev-a-2"], counter.values_at("places", "initialized", "build")
    assert_equal 201, @w.grant(task: OTHER_TASK).first
    assert_equal [403, "web_app_places_full"], refusal(@w.grant(task: THIRD_TASK))
  end

  # Finding 4 of the review of #295: a rollback to the artifact before
  # the control function's revision was followed (#291's) builds its
  # stores with the String SERVICE_BUILD, the artifact's key, which the
  # service stack still sets. No revision is ever an artifact's key, so
  # that artifact finds the count recounted under another deployment and
  # admits nothing until its own figures recount it.
  def test_a_rollback_to_the_artifact_that_followed_its_key_recounts_before_admitting
    @w.deps.config.web_app_places = 2
    follow_the_control_functions_revision("rev-a-1")
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 201, @w.grant.first
    @w.deps.store = Hosting::Store.new(@w.kv, edge: @w.edge, log: ->(line) { @w.lines << line }, clock: -> { @w.time },
                                              build: "hosting/made-up-earlier-artifact.zip")
    @w.instance_variable_set(:@control, nil)
    assert_equal [503, "unavailable"], refusal(@w.grant(task: OTHER_TASK)), "admission is closed after the rollback"
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true, "hosting/made-up-earlier-artifact.zip"], counter.values_at("places", "initialized", "build")
    assert_equal 201, @w.grant(task: OTHER_TASK).first
  end

  # Finding 7 of the review of #299: the artifact before #291 recounted
  # the count under its key. The upgrade looked at the count before its
  # own first recount, and was rolled back before that recount: the key is
  # the same as before, so the earlier artifact would trust a count the
  # newer build kept under its own rules. The newer build closes a count
  # another deployment recounted the first time it reads it, so the
  # earlier artifact recounts before it admits again.
  def test_a_rollback_before_the_upgrades_first_recount_recounts_before_admitting
    @w.deps.config.web_app_places = 2
    earlier = "hosting/made-up-earlier-artifact.zip"
    as_build = lambda do |build|
      @w.deps.store = Hosting::Store.new(@w.kv, edge: @w.edge, log: ->(line) { @w.lines << line }, clock: -> { @w.time },
                                                build: build)
      @w.instance_variable_set(:@control, nil)
    end
    as_build.call(earlier)
    Hosting::Jobs.new(@w.deps).figures
    assert_equal 201, @w.grant.first
    follow_the_control_functions_revision("rev-b-1") # the upgrade
    assert_equal [503, "unavailable"], refusal(@w.grant(task: OTHER_TASK)), "closed until the upgrade's recount"
    as_build.call(earlier) # the rollback, before that recount
    assert_equal [503, "unavailable"], refusal(@w.grant(task: OTHER_TASK)), "closed until the rollback's recount"
    Hosting::Jobs.new(@w.deps).figures
    assert_equal [1, true, earlier], counter.values_at("places", "initialized", "build")
    assert_equal 201, @w.grant(task: OTHER_TASK).first
  end

  # Finding 7: once the count is initialized, a recount whose scan fails
  # still makes the figures invocation fail, so the provisioning step's
  # check and the Errors alarm see it.
  def test_figures_fail_when_the_recount_fails_after_the_count_is_initialized
    @w.deploy!
    Hosting::Jobs.new(@w.deps).figures
    assert @w.store.web_places_initialized?
    kv = @w.kv
    original = kv.method(:scan)
    kv.define_singleton_method(:scan) do |table, consistent: false|
      raise "made-up scan failure" if consistent
      original.call(table, consistent: consistent)
    end
    error = assert_raises(RuntimeError) { Hosting::Jobs.new(@w.deps).figures }
    assert_match(/not initialized or not mended/, error.message)
    assert(@w.lines.any? { |line| line["event"] == "web_places_reconcile_failed" })
  end

  # The first write that moves the count and is refused runs the
  # initialization before its refusal reaches the caller.
  def initialize_after_the_first_refusal!
    kv = @w.kv
    store = @w.store
    world = @w
    original = kv.method(:write_all)
    done = false
    kv.define_singleton_method(:write_all) do |writes, **options|
      original.call(writes, **options)
    rescue Hosting::ConditionFailed
      if !done && writes.any? { |write| write[:key] == Hosting::Store::WEB_APP_PLACES }
        done = true
        store.reconcile_web_places(world.time)
      end
      raise
    end
  end
end
