require_relative "test_helper"

# The scheduled jobs (HA-12, HA-17, HA-20).
class JobsTest < Minitest::Test
  def setup
    @w = World.new
    @jobs = Hosting::Jobs.new(@w.deps)
  end

  def test_the_weekly_warm_invoke_reaches_only_live_web_apps_without_waiting
    deploy = @w.deploy!
    @w.accounts.limits[World::ACCOUNT] = 3
    @w.grant(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    @w.functions.async.clear
    assert_equal 1, @jobs.warm
    assert_equal [["app-#{deploy["app"]["app_id"]}", { "leverage" => "warm" }, "1"]], @w.functions.async
  end

  # Gate 1 (HA-13, HA-21): at the $800 bar the budget's stop is "Stop new
  # apps only". It records the stop and nothing else: live apps keep
  # serving, the edge keeps every shared site, no function is throttled,
  # and Share still publishes. The control API refuses new apps and new
  # deploys while the record is there (control_api_test.rb).
  def test_the_budget_stop_records_the_stop_and_leaves_live_apps_serving
    deploy = @w.deploy!(manifest: { "stack" => "static_site" })
    share = ->(on) { @w.call("PUT", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app/share", { "action_id" => World::ACTION, "shared" => on }) }
    share.call(true)
    name = deploy["app"]["name"]
    assert_equal [name], @w.edge.entries.keys
    concurrency = Fakes::Concurrency.new
    @w.deps.functions = concurrency

    assert_equal true, @jobs.budget_stop
    assert @w.store.new_apps_stopped?
    assert_empty concurrency.reserved, "no function is throttled"
    assert_equal [name], @w.edge.entries.keys, "the shared site stays at the edge"
    assert_equal({ "event" => "budget_stop" }, @w.lines.last)

    @jobs.figures
    assert_equal [name], @w.edge.entries.keys, "the hourly mend keeps it"
    assert_equal 200, share.call(false).first
    assert_empty @w.edge.entries
    assert_equal 200, share.call(true).first
    assert_equal [name], @w.edge.entries.keys, "Share still publishes while the stop holds"
  end

  def test_the_budget_stop_can_run_twice
    assert_equal true, @jobs.budget_stop
    assert_equal true, @jobs.budget_stop
    assert @w.store.new_apps_stopped?
  end

  def test_salts_cover_this_week_and_the_next_and_expire
    @jobs.rotate_salt
    this_week = @w.store.salt("2026-W49")
    assert_equal 32, this_week["salt"].unpack1("m0").bytesize
    assert_equal (Time.utc(2026, 12, 9, 10)).to_i, this_week["ttl"]
    refute_nil @w.store.salt("2026-W50")
    @jobs.rotate_salt
    assert_equal this_week, @w.store.salt("2026-W49"), "a week's salt is never replaced"
  end

  # ADR 0030, Waking and warm invokes: the spike's wake after more than 24
  # hours paused missed the 30-second bar, so the hosting service connects
  # to the cluster once a day. One statement, awake or asleep, waited for
  # and timed, and nothing recorded that the guard would read as app code.
  def test_the_daily_wake_connects_to_the_cluster_and_logs_how_long_it_took
    resuming = Object.new
    sent = []
    world = @w
    resuming.define_singleton_method(:execute) do |sql, timeout: nil|
      sent << [sql, timeout]
      world.time += 17.25
      [[1]]
    end
    @w.deps.database = resuming

    assert_equal 17.3, @jobs.wake_database
    assert_equal [["SELECT 1", nil]], sent
    assert_equal({ "event" => "database_wake", "seconds" => 17.3 }, @w.lines.last)
    assert_nil @w.store.app_activity_at, "the wake is not app code: the guard takes no app_requests path for it"
    assert_nil @w.store.guard_sent_at
  end

  # The wake reads no cluster state: it connects whether the cluster is
  # awake or not, so a CloudWatch reading that is missing or stale never
  # keeps it from waking the cluster.
  def test_the_daily_wake_connects_without_reading_the_clusters_state
    @w.deps.metrics = nil
    assert_equal 0.0, @jobs.wake_database
    assert_equal ["SELECT 1"], @w.database.statements
  end

  # A wake that never answered fails the invocation, so the function's
  # Errors alarm counts it.
  def test_a_failed_daily_wake_raises
    @w.database.fail_on = "SELECT 1"
    assert_raises(RuntimeError) { @jobs.wake_database }
    refute(@w.lines.any? { |line| line["event"] == "database_wake" })
  end

  def test_the_database_guard_runs_only_while_the_cluster_is_awake
    start = @w.time
    @w.metrics.database_state = :asleep
    assert_equal 0, @jobs.database_guard
    assert_empty @w.database.statements
    assert_equal start, @w.time, "asleep, the guard never sleeps between passes"
    @w.metrics.database_state = :unknown
    assert_equal 0, @jobs.database_guard, "an unreadable cluster is never taken for an awake one"
    assert_empty @w.database.statements
    assert_equal start, @w.time
    @w.metrics.database_state = :awake
    started = @w.time
    @jobs.database_guard
    first, sizes, leftovers, timeouts, *passes = @w.database.statements
    passes.unshift(first) # the long statements end before anything else
    assert_match(/pg_database_size/, sizes)
    assert_match(/datname LIKE 'making\\_app\\_%' OR datname LIKE 'dropping\\_app\\_%'/, leftovers)
    assert_equal Hosting::AppDatabase::TIMEOUTS_AGAIN, timeouts, "the timeouts are set again once a run"
    assert_equal 4, passes.length, "four passes in the minute"
    ending = "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename LIKE 'app\\_%' " \
             "AND ((state <> 'idle' AND now() - query_start > interval '30 seconds') " \
             "OR (state = 'idle' AND now() - state_change > interval '70 seconds'))"
    assert_equal [ending] * 4, passes
    assert_equal 42, @w.time - started, "14 seconds apart, within the function's 55 seconds"
  end

  # An awake cluster no app is using is left alone, so it can pause: every
  # statement the guard sends is activity that restarts the cluster's idle
  # timer. Measured on AWS on 5 December 2026: a guard that ran whenever
  # the cluster was awake kept it awake with no app traffic.
  def test_an_awake_cluster_no_app_is_using_is_left_to_pause
    @w.metrics.database_state = :awake
    start = @w.time
    {
      "quiet" => [nil, false],
      "draining" => [Hosting::Jobs::GUARD_ACTIVE_SECONDS + 60, true]
    }.each do |path, (age, held)|
      @w.metrics.router_request_age = age
      @w.metrics.connections_held = held
      @w.lines.clear
      assert_equal 0, @jobs.database_guard, path
      assert_empty @w.database.statements, "#{path}: no statement reaches the cluster"
      assert_equal start, @w.time, "#{path}: no pause between passes"
      assert_equal [{ "event" => "database_guard", "path" => path }], @w.lines, path
    end
  end

  # An app request within the active window, or a connection the cluster
  # still holds long after the router went quiet (a statement the login
  # let run on), still gets every pass.
  def test_the_guard_runs_while_an_app_may_hold_a_session
    @w.metrics.database_state = :awake
    {
      "app_requests" => [Hosting::Jobs::GUARD_ACTIVE_SECONDS, false],
      "connections_held" => [nil, true]
    }.each do |path, (age, held)|
      @w.time += 600 # past the back-off from the previous run's statements
      @w.metrics.router_request_age = age
      @w.metrics.connections_held = held
      @w.lines.clear
      @w.database.statements.clear
      @jobs.database_guard
      assert_equal({ "event" => "database_guard", "path" => path }, @w.lines.first, path)
      passes = @w.database.statements.grep(/pg_terminate_backend/)
      assert_equal 4, passes.length, "#{path}: four passes in the minute"
    end
  end

  # H1: on the connections_held path the guard's own Data API connection
  # outlives its run, so a guard that read the count again a minute later
  # would see itself and run forever. It counts only minutes from
  # GUARD_LINGER_SECONDS after its last statements, so it backs off and
  # leaves the cluster more than its 300 idle seconds between runs.
  def test_a_guard_seeing_held_connections_backs_off_so_the_cluster_can_pause
    @w.metrics.database_state = :awake
    @w.metrics.router_request_age = nil
    @w.metrics.connections_held = true
    start = @w.time
    paths = []
    sent = []
    13.times do |minute|
      @w.time = start + (60 * minute)
      @w.lines.clear
      @w.database.statements.clear
      @jobs.database_guard
      paths << @w.lines.first["path"]
      sent << [minute, @w.time] unless @w.database.statements.empty?
    end
    assert_equal %w[connections_held backing_off backing_off backing_off backing_off backing_off backing_off
                    connections_held backing_off backing_off backing_off backing_off backing_off], paths
    sent.each_cons(2) do |(_, ended), (minute, _)|
      assert_operator start + (60 * minute) - ended, :>, 300, "the cluster's idle time can run out between runs"
    end
  end

  # CloudWatch counts whole minutes from a start time it rounds down, so
  # the guard asks from the first whole minute that starts no earlier than
  # GUARD_LINGER_SECONDS after its last statement: a minute holding its own
  # lingering connection is never counted.
  def test_a_guard_counts_held_connections_only_from_whole_minutes_after_its_linger
    @w.metrics.database_state = :awake
    @w.metrics.router_request_age = nil
    @w.metrics.connections_held = true
    @w.time = Time.at((@w.time.to_i / 60 * 60) + 2).utc
    @jobs.database_guard
    sent = @w.store.guard_sent_at
    @w.metrics.held_since_asked.clear
    @w.time = sent + Hosting::Jobs::GUARD_LINGER_SECONDS + 300
    @jobs.database_guard
    since = @w.metrics.held_since_asked.last
    refute_nil since, "the guard asked about held connections"
    assert_equal 0, since.to_i % 60, "the guard asks from a whole minute"
    assert_operator since, :>=, sent + Hosting::Jobs::GUARD_LINGER_SECONDS
  end

  # H2: the hosting service runs app code itself, outside the router: a
  # deploy's migrate and health check events, and the weekly warm invoke.
  # Each counts as an app request and starts the same draining clock.
  def test_a_deploys_migrate_event_counts_as_an_app_request
    @w.metrics.router_request_age = nil
    @w.deploy!
    ran = @w.store.app_activity_at
    refute_nil ran, "the deploy recorded running the app"
    assert_guard_paths_from(ran)
  end

  def test_the_weekly_warm_invoke_counts_as_an_app_request
    @w.deploy!
    @w.metrics.router_request_age = nil
    @w.time += 3600
    assert_operator @w.time - @w.store.app_activity_at, :>, Hosting::Jobs::GUARD_DRAIN_SECONDS
    assert_equal 1, @jobs.warm
    assert_equal @w.time, @w.store.app_activity_at
    assert_guard_paths_from(@w.time)
  end

  # Gate 4: the guard ends statements past the 25-second timeout plus a
  # margin, which the login may have turned off for its session.
  def test_the_guard_ends_statements_past_the_timeout_the_login_could_override
    assert_equal 30, Hosting::AppDatabase::GUARD_SECONDS
    assert_operator Hosting::AppDatabase::GUARD_SECONDS, :>, Hosting::AppDatabase::STATEMENT_SECONDS
    assert_operator Hosting::Jobs::GUARD_PAUSE * (Hosting::Jobs::GUARD_PASSES - 1), :<=, Hosting::Jobs::GUARD_BUDGET
  end

  # A failure to set the timeouts again is logged and stops nothing: the
  # later passes still end long statements and idle sessions.
  def test_a_failure_to_set_the_timeouts_again_leaves_the_passes_running
    @w.metrics.database_state = :awake
    @w.database.fail_on = "DO $timeouts$"
    @jobs.database_guard
    assert_equal 1, @w.database.statements.count(Hosting::AppDatabase::TIMEOUTS_AGAIN)
    assert_equal 4, @w.database.statements.grep(/pg_terminate_backend/).length
    assert_equal [{ "event" => "database_timeouts_failed", "error" => "RuntimeError" }],
                 @w.lines.select { |line| line["event"] == "database_timeouts_failed" }
  end

  # The timeouts statement is given at most TIMEOUTS_SECONDS, so the
  # passes after it keep their time.
  def test_setting_the_timeouts_again_is_given_at_most_its_cap
    @w.metrics.database_state = :awake
    @jobs.database_guard
    assert_equal 3, Hosting::Jobs::TIMEOUTS_SECONDS
    assert_equal [[Hosting::AppDatabase::TIMEOUTS_AGAIN, Hosting::Jobs::TIMEOUTS_SECONDS]], timeouts_sent
  end

  # Late in the run it is given only what is left of GUARD_BUDGET, and with
  # too little left it is not sent.
  def test_setting_the_timeouts_again_is_given_only_what_is_left
    @w.metrics.database_state = :awake
    with_clock_moved_at("pg_database_size", Hosting::Jobs::GUARD_BUDGET - 2) { @jobs.database_guard }
    assert_equal [[Hosting::AppDatabase::TIMEOUTS_AGAIN, 2]], timeouts_sent

    @w.time += 600
    @w.database.statements.clear
    with_clock_moved_at("pg_database_size", Hosting::Jobs::GUARD_BUDGET - 1) { @jobs.database_guard }
    refute_includes @w.database.statements, Hosting::AppDatabase::TIMEOUTS_AGAIN, "no time left for it"
  end

  # A reset that runs to its timeout is logged and stops nothing. With no
  # time spent before it, the four passes still fit in GUARD_BUDGET.
  def test_a_reset_at_its_timeout_with_no_earlier_time_spent_keeps_four_passes
    @w.metrics.database_state = :awake
    slow_reset { @jobs.database_guard }
    assert_equal 4, @w.database.statements.grep(/pg_terminate_backend/).length, "four passes in the minute"
    assert_equal [{ "event" => "database_timeouts_failed", "error" => "Timeout::Error" }],
                 @w.lines.select { |line| line["event"] == "database_timeouts_failed" }
  end

  # When the first pass's earlier work took time, a reset at its timeout
  # costs the run's last pass: three passes, and the run still ends within
  # GUARD_BUDGET. The next run ends sessions again.
  def test_a_reset_at_its_timeout_after_earlier_work_costs_the_last_pass
    @w.metrics.database_state = :awake
    started = @w.time
    with_clock_moved_at("pg_database_size", 1) { slow_reset { @jobs.database_guard } }
    assert_equal [[Hosting::AppDatabase::TIMEOUTS_AGAIN, Hosting::Jobs::TIMEOUTS_SECONDS]], timeouts_sent
    assert_equal 3, @w.database.statements.grep(/pg_terminate_backend/).length, "the fourth pass is dropped"
    assert_equal 1 + Hosting::Jobs::TIMEOUTS_SECONDS + (2 * Hosting::Jobs::GUARD_PAUSE), @w.time - started
    assert_operator @w.time - started, :<=, Hosting::Jobs::GUARD_BUDGET
  end

  # Runs the block with the timeouts statement taking its whole timeout
  # and then failing, as a statement cut off at its deadline does.
  def slow_reset
    world = @w
    database = @w.database
    execute = database.method(:execute)
    database.define_singleton_method(:execute) do |sql, **options|
      if sql == Hosting::AppDatabase::TIMEOUTS_AGAIN
        database.timeouts << [sql, options[:timeout]]
        world.time += options.fetch(:timeout)
        raise Timeout::Error, "made-up slow reset"
      end
      execute.call(sql, **options)
    end
    yield
  ensure
    database.define_singleton_method(:execute, execute)
  end

  def timeouts_sent
    @w.database.timeouts.select { |sql, _| sql == Hosting::AppDatabase::TIMEOUTS_AGAIN }
  end

  # Runs the block with the clock moved on by seconds when a statement
  # containing marker is sent.
  def with_clock_moved_at(marker, seconds)
    world = @w
    database = @w.database
    execute = database.method(:execute)
    database.define_singleton_method(:execute) do |sql, **options|
      world.time += seconds if sql.include?(marker)
      execute.call(sql, **options)
    end
    yield
  ensure
    database.define_singleton_method(:execute, execute)
  end

  # Gate 4: a database over the cap is closed by the guard within the
  # minute: no new connection, read-only, writes revoked, sessions ended.
  def test_the_guard_closes_a_full_database_at_once
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    login = "app_#{app_id}"
    @w.metrics.database_state = :awake
    @w.database.sizes[login] = 1024**3 + 1
    @w.database.sizes["app_aaaaaaaaaaaa"] = 1024**3 + 1 # a database with no app record is left alone
    @w.database.statements.clear
    @jobs.database_guard
    # Under the app's database lease (ADR 0035): its fence raised, the
    # size, the login's connection limit and its sessions read again, then
    # the closing, fenced.
    closing = [
      "SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname = '#{login}'",
      "SELECT rolconnlimit FROM pg_roles WHERE rolname = '#{login}'",
      "SELECT count(*) FROM pg_stat_activity WHERE usename = '#{login}'",
      "ALTER ROLE #{login} CONNECTION LIMIT 0",
      "PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'",
      "ALTER DATABASE #{login} SET default_transaction_read_only = on",
      "REVOKE CONNECT, CREATE, TEMPORARY ON DATABASE #{login} FROM #{login}"
    ]
    assert_equal closing, @w.database.statements[5, 7], "in this order: no new session, the open ones end, then the best effort"
    refute @w.database.statements.any? { |sql| sql.include?("app_aaaaaaaaaaaa") && !sql.include?("pg_database_size") }
    assert @w.store.app(app_id)["database_full"]

    @w.database.statements.clear
    @jobs.database_guard
    refute @w.database.statements.any? { |sql| sql.include?("CONNECTION LIMIT") }, "an app already closed is not closed again"
  end

  def test_figures_fold_lines_sizes_and_the_database_limit
    deploy = @w.deploy!
    app_id = deploy["app"]["app_id"]
    @w.logs.rows["datefloor"] = [
      { "app" => app_id, "day" => "2026-12-01 00:00:00.000", "views" => "4", "wakeups" => "1", "errors" => "2" },
      { "app" => app_id, "day" => "2026-11-30 00:00:00.000", "views" => "6", "wakeups" => "0", "errors" => "0" }
    ]
    @w.logs.rows["count_distinct"] = [{ "app" => app_id, "visitors" => "3", "last_visit" => "2026-12-01 09:30:00.000" }]

    @w.metrics.database_state = :unknown
    @w.database.statements.clear
    @jobs.figures
    app = @w.store.app(app_id)
    assert_equal({ "as_of" => "2026-12-01T10:00:00.000Z", "views_7d" => 10, "wake_ups_7d" => 1, "server_errors_7d" => 2,
                   "visitors_7d" => 3, "last_visit_at" => "2026-12-01T09:30:00.000Z" }, app["figures"])
    assert_equal 150_000_000, app["image_size_bytes"]
    assert_empty @w.database.statements, "a paused cluster is never woken for a size"

    @w.metrics.database_state = :awake
    @w.database.sizes["app_#{app_id}"] = 1024**3 + 1
    @jobs.figures
    login = "app_#{app_id}"
    assert @w.store.app(app_id)["database_full"]
    assert_includes @w.database.statements, "ALTER ROLE #{login} CONNECTION LIMIT 0"
    assert_includes @w.database.statements, "ALTER DATABASE #{login} SET default_transaction_read_only = on"
    assert_includes @w.database.statements, "PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'"
    _, body = @w.call("GET", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app")
    assert body["app"]["database_full"]

    # A deploy of a full app keeps it closed.
    @w.database.statements.clear
    @w.deploy!(digest: World::OTHER_DIGEST)
    assert_includes @w.database.statements, "ALTER ROLE #{login} CONNECTION LIMIT 0"
    assert_includes @w.database.statements, "REVOKE CONNECT, CREATE, TEMPORARY ON DATABASE #{login} FROM #{login}"
    refute @w.database.statements.any? { |sql| sql.start_with?("GRANT") && !sql.end_with?("TO CURRENT_USER WITH INHERIT TRUE, SET TRUE") },
           "the login is granted nothing back; only the administrator's membership is repeated"

    @w.database.statements.clear
    @w.database.sizes["app_#{app_id}"] = 1000
    @jobs.figures
    refute @w.store.app(app_id)["database_full"]
    assert_equal ["GRANT CONNECT, CREATE, TEMPORARY ON DATABASE #{login} TO #{login}",
                  "ALTER DATABASE #{login} RESET default_transaction_read_only",
                  "ALTER ROLE #{login} CONNECTION LIMIT 5"], @w.database.statements.drop(6)
  end

  # The hourly figures record each app's whole image store, every image in
  # its repository and not only the live one, and log the sum over the
  # live and reserved apps for the alarm on it (infra/hosted-apps/alarms.yaml).
  def test_figures_record_each_repositorys_size_and_log_the_sum
    first = @w.deploy!["app"]["app_id"]
    @w.registry.push(first, World::OTHER_DIGEST, size_bytes: 20_000_000)
    @w.accounts.limits[World::ACCOUNT] = 3
    _, grant = @w.grant(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")
    second = grant["app"]["app_id"]
    @w.registry.push(second, World::DIGEST, size_bytes: 5_000_000)
    @w.lines.clear
    asked = 0
    @w.registry.define_singleton_method(:image) { |*| asked += 1 }
    @jobs.figures
    assert_equal 170_000_000, @w.store.app(first)["repository_size_bytes"]
    assert_equal 150_000_000, @w.store.app(first)["image_size_bytes"], "the live image's own size is kept as before"
    assert_equal 5_000_000, @w.store.app(second)["repository_size_bytes"]
    assert_equal [{ "event" => "image_store_size", "bytes" => 175_000_000, "repositories" => 2, "unread" => 0 }],
                 @w.lines.select { |line| line["event"] == "image_store_size" }
    assert_equal [first, second].sort, @w.registry.reads.sort, "each repository is read once"
    assert_equal 0, asked, "and no image is asked for apart from that read"
  end

  def test_figures_log_an_empty_image_store_as_zero
    @w.lines.clear
    @jobs.figures
    assert_equal [{ "event" => "image_store_size", "bytes" => 0, "repositories" => 0, "unread" => 0 }],
                 @w.lines.select { |line| line["event"] == "image_store_size" }
  end

  # An approved image whose grant expired before its deploy started, and
  # another image in the repository, are handed to a teardown worker,
  # which deletes them; the live image stays.
  def test_images_nothing_may_bring_live_are_pruned_and_the_live_one_stays
    app_id = @w.deploy!["app"]["app_id"]
    _, grant = @w.grant(digest: World::OTHER_DIGEST)
    @w.registry.push(app_id, World::OTHER_DIGEST)
    @w.registry.push(app_id, World::THIRD_DIGEST)
    @w.functions.async.clear
    @jobs.figures
    assert_equal [{ "prune_images" => app_id, "digests" => [World::THIRD_DIGEST] }], prunes,
                 "the newest grant may still start: only the other image is extra"
    @w.run_teardown_worker
    assert_nil @w.registry.image(app_id, World::THIRD_DIGEST)
    refute_nil @w.registry.image(app_id, World::OTHER_DIGEST), "its grant may still start a deploy"

    @w.time = Time.iso8601(grant["expires_at"]) + Hosting::Images::GRANT_MARGIN + 1
    @w.functions.async.clear
    @jobs.figures
    assert_equal [{ "prune_images" => app_id, "digests" => [World::OTHER_DIGEST] }], prunes
    @w.run_teardown_worker
    assert_nil @w.registry.image(app_id, World::OTHER_DIGEST), "an expired grant's image is deleted"
    refute_nil @w.registry.image(app_id, World::DIGEST), "the live image stays"

    @w.functions.async.clear
    @jobs.figures
    assert_empty prunes, "nothing more to prune"
  end

  # A repository that cannot be read is logged and counted as last
  # recorded; the other apps are sized, and the run fails afterwards so
  # its alarm fires.
  def test_one_unreadable_repository_does_not_stop_the_others
    first = @w.deploy!["app"]["app_id"]
    @w.accounts.limits[World::ACCOUNT] = 3
    second = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")["app"]["app_id"]
    @w.registry.push(first, World::OTHER_DIGEST, size_bytes: 20_000_000)
    @jobs.figures
    assert_equal 170_000_000, @w.store.app(first)["repository_size_bytes"]
    @w.registry.push(first, World::THIRD_DIGEST, size_bytes: 1)
    @w.registry.read_failures = { first => RuntimeError.new("made-up ECR failure") }
    @w.lines.clear
    @w.functions.async.clear
    error = assert_raises(RuntimeError) { @jobs.figures }
    assert_match "1 image repositories were not read: #{first}", error.message
    assert_includes @w.lines, { "event" => "image_store_read_failed", "app_id" => first, "error" => "RuntimeError" }
    assert_equal 150_000_000, @w.store.app(second)["repository_size_bytes"]
    assert_equal 170_000_000, @w.store.app(first)["repository_size_bytes"], "the size last recorded stays"
    assert_includes @w.lines, { "event" => "image_store_size", "bytes" => 320_000_000, "repositories" => 1, "unread" => 1 }
    refute_nil @w.store.app(first).dig("figures", "as_of"), "its other figures are written all the same"
  end

  # The reads of the repositories have a time limit in all. Past it, the
  # sum is still logged, with each repository not read counted as last
  # recorded, the rest of the run goes on, and the run fails at its end.
  # The next hour starts from another app.
  def test_the_image_reads_stop_at_their_time_limit_and_the_sum_is_still_logged
    @w.accounts.limits[World::ACCOUNT] = 4
    apps = [1, 2, 3].map do |n|
      @w.deploy!(task: "00000000-0000-4000-8000-00000000050#{n}", action: "00000000-0000-4000-8000-00000000060#{n}")["app"]["app_id"]
    end
    @jobs.figures
    order = @w.registry.reads.dup
    assert_equal apps.sort, order.sort
    world = @w
    slow = @w.registry.method(:repository_images)
    @w.registry.define_singleton_method(:repository_images) do |app_id, **options|
      world.time += Hosting::Jobs::IMAGE_READ_SECONDS / 2
      slow.call(app_id, **options)
    end
    @w.registry.push(order[0], World::OTHER_DIGEST, size_bytes: 1_000_000)
    @w.registry.reads.clear
    @w.lines.clear
    mended = false
    mend = @w.store.method(:reconcile_edge)
    @w.store.define_singleton_method(:reconcile_edge) do
      mended = true
      mend.call
    end
    error = assert_raises(RuntimeError) { @jobs.figures }
    assert_equal order.first(2), @w.registry.reads, "the third read would begin past the limit"
    assert_match "1 image repositories were not read: #{order[2]}", error.message
    assert_includes @w.lines, { "event" => "image_store_read_failed", "app_id" => order[2], "error" => "out_of_time" }
    assert_equal [{ "event" => "image_store_size", "bytes" => 451_000_000, "repositories" => 2, "unread" => 1 }],
                 @w.lines.select { |line| line["event"] == "image_store_size" }
    assert mended, "the mends ran"

    @w.registry.define_singleton_method(:repository_images, slow)
    @w.time += 3600
    @w.registry.reads.clear
    @jobs.figures
    assert_equal order.rotate(1), @w.registry.reads, "the next hour starts one app on"
  end

  # A repository with more images than one run reads is counted as what
  # was read of it, or as last recorded when that is more; what was read
  # is still handed over for deletion, and the run fails at its end.
  def test_a_repository_too_large_to_read_whole_is_counted_in_part_and_still_pruned
    app_id = @w.deploy!["app"]["app_id"]
    pages = Hosting::Jobs::REPOSITORY_PAGES
    (pages * Fakes::Registry::PAGE).times { |i| @w.registry.push(app_id, format("%064x", i + 1), size_bytes: 10) }
    @w.lines.clear
    @w.functions.async.clear
    error = assert_raises(RuntimeError) { @jobs.figures }
    assert_match "1 image repositories were not read: #{app_id}", error.message
    assert_includes @w.lines, { "event" => "image_store_read_failed", "app_id" => app_id, "error" => "too_large" }
    read = (pages * Fakes::Registry::PAGE) - 1
    assert_equal [{ "event" => "image_store_size", "bytes" => 150_000_000 + (read * 10), "repositories" => 0, "unread" => 1 }],
                 @w.lines.select { |line| line["event"] == "image_store_size" }
    refute @w.store.app(app_id).key?("repository_size_bytes"), "a part is not recorded as the whole"
    assert_equal [Hosting::Jobs::PRUNE_BATCH], prunes.map { |payload| payload["digests"].length }
  end

  # One worker is handed at most PRUNE_BATCH digests of an app; the next
  # hour hands over what is left.
  def test_one_hour_hands_over_a_bounded_number_of_digests
    app_id = @w.deploy!["app"]["app_id"]
    extra = (1..(Hosting::Jobs::PRUNE_BATCH + 100)).map { |i| format("%064x", i) }
    extra.each { |digest| @w.registry.push(app_id, digest) }
    @w.functions.async.clear
    @jobs.figures
    first = prunes.sole["digests"]
    assert_equal [500, 500, []], [Hosting::Jobs::PRUNE_BATCH, first.uniq.length, first - extra]
    @w.run_teardown_worker
    assert_equal 101, @w.registry.images[app_id].length
    @w.time += 3600
    @w.functions.async.clear
    @jobs.figures
    assert_equal (extra - first).sort, prunes.sole["digests"].sort
    @w.run_teardown_worker
    assert_equal [World::DIGEST], @w.registry.images[app_id].keys
  end

  # Images the registry will not delete are logged and come back each
  # hour; each hour's batch begins where the last ended, so the other
  # images still get their turn.
  def test_images_the_registry_will_not_delete_do_not_keep_the_others_waiting
    app_id = @w.deploy!["app"]["app_id"]
    stuck = (1..Hosting::Jobs::PRUNE_BATCH).map { |i| format("%064x", i) }
    others = (1..100).map { |i| format("%064x", 10_000 + i) }
    (stuck + others).each { |digest| @w.registry.push(app_id, digest) }
    @w.registry.delete_refusals = stuck.to_h { |digest| [digest, "ImageReferencedByManifestList"] }
    @w.lines.clear
    hours = 0
    while hours < 4 && !(others & @w.registry.images[app_id].keys).empty?
      hours += 1
      @w.functions.async.clear
      @jobs.figures
      assert_operator prunes.sole["digests"].length, :<=, Hosting::Jobs::PRUNE_BATCH
      @w.run_teardown_worker
      @w.time += 3600
    end
    assert_empty others & @w.registry.images[app_id].keys, "every other image went, after #{hours} hours"
    assert_equal stuck.length + 1, @w.registry.images[app_id].length
    assert_includes @w.lines, { "event" => "image_delete_refused", "app_id" => app_id, "digest" => stuck.first,
                                "code" => "ImageReferencedByManifestList" }
    assert_equal 100, @w.lines.select { |line| line["event"] == "images_pruned" }.sum { |line| line["deleted"] }
  end

  # A hand-over that fails is logged as that, not as a failed read: the
  # repository's size is recorded, the other apps go on, and the run
  # fails at its end.
  def test_a_deletion_that_cannot_be_handed_over_is_logged_as_that
    first = @w.deploy!["app"]["app_id"]
    @w.accounts.limits[World::ACCOUNT] = 3
    second = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")["app"]["app_id"]
    [first, second].each { |app_id| @w.registry.push(app_id, World::THIRD_DIGEST, size_bytes: 1) }
    functions = @w.functions
    invoke = functions.method(:invoke_async)
    functions.define_singleton_method(:invoke_async) do |name, payload, **options|
      raise "made-up invoke failure" if payload["prune_images"] == first
      invoke.call(name, payload, **options)
    end
    @w.lines.clear
    @w.functions.async.clear
    error = assert_raises(RuntimeError) { @jobs.figures }
    assert_match "the image deletions of 1 apps were not started: #{first}", error.message
    assert_includes @w.lines, { "event" => "image_prune_not_started", "app_id" => first, "error" => "RuntimeError" }
    assert_empty(@w.lines.select { |line| line["event"] == "image_store_read_failed" })
    assert_equal 150_000_001, @w.store.app(first)["repository_size_bytes"]
    assert_includes @w.lines, { "event" => "image_store_size", "bytes" => 300_000_002, "repositories" => 2, "unread" => 0 }
    assert_equal [{ "prune_images" => second, "digests" => [World::THIRD_DIGEST] }], prunes
  end

  private def prunes
    @w.functions.async.select { |name, _| name == "leverage-hosting-teardown" }.map { |entry| entry[1] }.select { |payload| payload["prune_images"] }
  end

  # One failing close never stops the guard from closing the next app.
  def test_one_database_that_will_not_close_does_not_stop_the_guard
    first = @w.deploy!["app"]["app_id"]
    @w.accounts.limits[World::ACCOUNT] = 3
    second = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")["app"]["app_id"]
    @w.metrics.database_state = :awake
    [first, second].each { |id| @w.database.sizes["app_#{id}"] = 1024**3 + 1 }
    @w.database.fail_on = "ALTER ROLE app_#{first} CONNECTION LIMIT 0"
    @w.database.statements.clear
    @jobs.database_guard
    refute @w.store.app(first)["database_full"]
    assert @w.store.app(second)["database_full"]
    assert_includes @w.database.statements, "ALTER ROLE app_#{second} CONNECTION LIMIT 0"
    failed = @w.lines.find { |line| line["event"] == "database_close_failed" }
    assert_equal [first, "RuntimeError"], failed.values_at("app_id", "error")
  end

  def test_figures_go_on_when_one_database_will_not_close
    first = @w.deploy!["app"]["app_id"]
    @w.metrics.database_state = :awake
    @w.database.sizes["app_#{first}"] = 1024**3 + 1
    @w.database.fail_on = "ALTER ROLE app_#{first} CONNECTION LIMIT 0"
    @jobs.figures
    refute @w.store.app(first)["database_full"]
    assert_equal first, @w.lines.find { |line| line["event"] == "database_close_failed" }["app_id"]
    refute_nil @w.store.app(first)["figures"], "the app's figures were still written"
  end

  # HA-20: a removal deletes the app's daily figures. The hourly fold
  # never writes them again: not for an app it reads removed, and not
  # for one whose removal ends after the fold read it live.
  def test_figures_never_bring_back_the_days_of_a_removed_app
    removed = @w.deploy!["app"]["app_id"]
    Hosting::Remover.new(@w.deps).run(removed)
    assert_equal "removed", @w.store.app(removed)["state"]
    @w.accounts.limits[World::ACCOUNT] = 3
    racing = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")["app"]["app_id"]
    @w.logs.rows["datefloor"] = [removed, racing].map do |app_id|
      { "app" => app_id, "day" => "2026-12-01 00:00:00.000", "views" => "4", "wakeups" => "1", "errors" => "2" }
    end
    store = @w.store
    deps = @w.deps
    all_apps = store.method(:all_apps)
    store.define_singleton_method(:all_apps) do
      apps = all_apps.call
      Hosting::Remover.new(deps).run(racing)
      apps
    end
    @jobs.figures
    store.define_singleton_method(:all_apps, all_apps)
    assert_equal "removed", @w.store.app(racing)["state"]
    assert_empty @w.store.days(removed), "the removed app's figures stay deleted"
    assert_empty @w.store.days(racing), "the app removed while the fold ran too"
  end

  # A day written just before the app was marked removing is not yet in an
  # eventually consistent read of the figures table. The removal reads
  # the rows it deletes consistently, so none is left behind.
  def test_a_removal_deletes_a_day_a_lagging_read_would_miss
    app_id = @w.deploy!["app"]["app_id"]
    @w.kv.lag!(:figures)
    assert @w.store.put_day(app_id, "2026-12-01", { "views" => 4, "wake_ups" => 1, "server_errors" => 0 })
    Hosting::Remover.new(@w.deps).run(app_id)
    @w.kv.settle!
    assert_equal "removed", @w.store.app(app_id)["state"]
    assert_empty @w.store.days(app_id)
  end

  # HA-20: a removed app that an admin made private is still read by the
  # admin page, with no visitor figures: the removal clears the 7-day
  # summary, and a fold that read the app live before the removal ended
  # does not write it back.
  def test_a_removed_private_app_shows_no_visitor_figures
    app_id = @w.deploy!["app"]["app_id"]
    @w.logs.rows["datefloor"] = [{ "app" => app_id, "day" => "2026-12-01 00:00:00.000", "views" => "4", "wakeups" => "1", "errors" => "0" }]
    @w.logs.rows["count_distinct"] = [{ "app" => app_id, "visitors" => "3", "last_visit" => "2026-12-01 09:30:00.000" }]
    @jobs.figures
    assert_equal 3, @w.store.app(app_id).dig("figures", "visitors_7d")
    assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {}).first
    store = @w.store
    deps = @w.deps
    all_apps = store.method(:all_apps)
    store.define_singleton_method(:all_apps) do
      apps = all_apps.call
      Hosting::Remover.new(deps).run(app_id)
      apps
    end
    @jobs.figures
    store.define_singleton_method(:all_apps, all_apps)
    assert_equal "removed", @w.store.app(app_id)["state"]
    status, body = @w.admin_call("GET", "/admin/v1/apps/#{app_id}")
    assert_equal 200, status
    assert_equal [0, 0, nil], body["figures"].values_at("visitors_7d", "views_7d", "last_visit_at")
    listed = @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").last["apps"].sole
    assert_equal [app_id, 0, nil], listed.values_at("app_id", "views_7d", "last_visit_at")
  end

  # The admin page's daily views of a removed app an admin made private,
  # while the figures table's eventually consistent reads still lag the
  # removal's deletion of its days: none are shown, all time or per day.
  def test_a_removed_private_app_shows_no_daily_views_through_a_lagging_read
    app_id = @w.deploy!["app"]["app_id"]
    today = @w.deps.now.utc.to_date.iso8601
    assert @w.store.put_day(app_id, today, { "views" => 4, "wake_ups" => 1, "server_errors" => 0 })
    assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {}).first
    @w.kv.lag!(:figures)
    Hosting::Remover.new(@w.deps).run(app_id)
    refute_empty @w.store.days(app_id), "the lagging read still sees the deleted day"
    status, body = @w.admin_call("GET", "/admin/v1/apps/#{app_id}")
    @w.kv.settle!
    assert_equal [200, "removed"], [status, body["state"]]
    assert_equal 0, body["figures"]["views_all_time"]
    assert_equal [0] * 14, body["figures"]["views_per_day"].map { |day| day["views"] }
  end

  # The account's app list while the records table's index still lags a
  # removal: the index gives the apps, and each is read again from the
  # table before it is shown, so the removed app an admin made private
  # shows no visitor figures, and one not made private is not listed.
  def test_the_app_list_shows_a_just_removed_app_as_it_now_is_through_a_lagging_index
    flagged = @w.deploy!["app"]["app_id"]
    @w.accounts.limits[World::ACCOUNT] = 3
    plain = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")["app"]["app_id"]
    @w.logs.rows["count_distinct"] = [flagged, plain].map do |app_id|
      { "app" => app_id, "visitors" => "3", "last_visit" => "2026-12-01 09:30:00.000" }
    end
    @jobs.figures
    assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{flagged}/make-private", {}).first
    @w.kv.lag!(:records)
    [flagged, plain].each { |app_id| Hosting::Remover.new(@w.deps).run(app_id) }
    stale = @w.store.apps_for_account(World::ACCOUNT).to_h { |app| [app["app_id"], app["state"]] }
    assert_equal({ flagged => "live", plain => "live" }, stale, "the index still lags")
    listed = @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").last["apps"]
    @w.kv.settle!
    assert_equal [[flagged, "removed", 0, nil]], listed.map { |app| app.values_at("app_id", "state", "views_7d", "last_visit_at") }
  end

  # A record removed by an earlier release kept its figures summary.
  # Neither admin read shows it: whenever the state is removed, the list
  # and the app page show no visitor figures.
  def test_an_app_removed_with_its_summary_kept_shows_no_figures_on_either_admin_read
    app_id = @w.deploy!["app"]["app_id"]
    assert_equal 200, @w.admin_call("POST", "/admin/v1/apps/#{app_id}/make-private", {}).first
    Hosting::Remover.new(@w.deps).run(app_id)
    key = { "pk" => "APP##{app_id}", "sk" => "APP" }
    assert_equal "removed", @w.kv.get(:records, key)["state"]
    @w.kv.update(:records, key, set: { "figures" => {
                   "as_of" => "2026-12-01T09:00:00Z", "views_7d" => 9, "visitors_7d" => 4, "wake_ups_7d" => 2,
                   "server_errors_7d" => 1, "last_visit_at" => "2026-12-01T09:30:00Z"
                 } })
    listed = @w.admin_call("GET", "/admin/v1/accounts/#{World::ACCOUNT}/apps").last["apps"]
    assert_equal [[app_id, "removed", 0, nil, false]],
                 listed.map { |app| app.values_at("app_id", "state", "views_7d", "last_visit_at", "awake") }
    status, page = @w.admin_call("GET", "/admin/v1/apps/#{app_id}")
    assert_equal 200, status
    assert_equal [nil, 0, 0, 0, 0, nil],
                 page["figures"].values_at("as_of", "views_7d", "visitors_7d", "wake_ups_7d", "server_errors_7d", "last_visit_at")
  end

  # A view on Monday morning and one on Monday afternoon. The fold on
  # Tuesday morning counts both. The fold at Wednesday noon reads from
  # midnight of Tuesday, the oldest date no fold read whole: Monday is
  # not written again with a part of its views; the seven-day and
  # all-time totals stay two.
  def test_a_day_the_window_covers_only_in_part_keeps_its_whole_count
    app_id = @w.deploy!["app"]["app_id"]
    visits = [Time.utc(2026, 11, 30, 8), Time.utc(2026, 11, 30, 14)]
    @w.logs.define_singleton_method(:query) do |from, to, query|
      next [] unless query.include?("datefloor")

      visits.select { |at| at.between?(from, to) }.group_by { |at| at.to_date }.map do |day, views|
        { "app" => app_id, "day" => "#{day.iso8601} 00:00:00.000", "views" => views.length.to_s, "wakeups" => "0", "errors" => "0" }
      end
    end
    @w.time = Time.utc(2026, 12, 1, 10)
    @jobs.figures
    assert_equal [["2026-11-30", 2]], @w.store.days(app_id).map { |day| day.values_at("day", "views") }
    @w.time = Time.utc(2026, 12, 2, 12)
    @jobs.figures
    assert_equal [["2026-11-30", 2]], @w.store.days(app_id).map { |day| day.values_at("day", "views") }
    assert_equal 2, @w.store.app(app_id).dig("figures", "views_7d")
    assert_equal 2, @w.admin_call("GET", "/admin/v1/apps/#{app_id}").last.dig("figures", "views_all_time")
  end

  # The router's lines answered from a list of visits, grouped by UTC
  # date as the day query groups them; every day query's window is kept.
  def visits_for(app_id, visits, windows = [])
    @w.logs.define_singleton_method(:query) do |from, to, query|
      next [] unless query.include?("datefloor")

      windows << [from, to]
      visits.select { |at| at.between?(from, to) }.group_by { |at| at.to_date }.map do |day, views|
        { "app" => app_id, "day" => "#{day.iso8601} 00:00:00.000", "views" => views.length.to_s, "wakeups" => "0", "errors" => "0" }
      end
    end
    windows
  end

  def views_by_day(app_id)
    @w.store.days(app_id, consistent: true).map { |day| day.values_at("day", "views") }
  end

  # The last fold on Monday at 23:00, a view at 23:30, and no fold
  # succeeds until Wednesday at 01:00. That fold reads from midnight of
  # Monday, the oldest date no fold read whole, and writes Monday's
  # complete count.
  def test_a_fold_after_missed_runs_writes_the_whole_count_of_the_oldest_date_not_folded_whole
    app_id = @w.deploy!["app"]["app_id"]
    windows = visits_for(app_id, [Time.utc(2026, 11, 30, 8), Time.utc(2026, 11, 30, 23, 30)])
    @w.time = Time.utc(2026, 11, 30, 23)
    @jobs.figures
    assert_equal [["2026-11-30", 1]], views_by_day(app_id)
    @w.time = Time.utc(2026, 12, 2, 1)
    @jobs.figures
    assert_equal [["2026-11-30", 2]], views_by_day(app_id)
    assert_equal Time.utc(2026, 11, 30), windows.last.first
    assert_equal 2, @w.store.app(app_id).dig("figures", "views_7d")
  end

  # A fold that could not write every app's days leaves the oldest date
  # not folded whole where it was: the next fold reads from there again.
  def test_a_fold_whose_day_write_failed_folds_the_same_dates_again
    app_id = @w.deploy!["app"]["app_id"]
    windows = visits_for(app_id, [Time.utc(2026, 11, 30, 8), Time.utc(2026, 11, 30, 23, 30)])
    @w.time = Time.utc(2026, 11, 30, 23)
    @jobs.figures
    @w.time = Time.utc(2026, 12, 1, 10)
    restore = busy_for(app_id, Float::INFINITY, summary: 0)
    assert_raises(RuntimeError) { @jobs.figures }
    restore.call
    assert_equal [["2026-11-30", 1]], views_by_day(app_id)
    @w.time = Time.utc(2026, 12, 3, 1)
    @jobs.figures
    assert_equal [["2026-11-30", 2]], views_by_day(app_id)
    assert_equal Time.utc(2026, 11, 30), windows.last.first
  end

  # In steady hourly runs each fold reads from midnight of yesterday: a
  # line the logs took in late is still counted the next day.
  def test_a_fold_in_steady_runs_reads_from_midnight_of_yesterday
    app_id = @w.deploy!["app"]["app_id"]
    windows = visits_for(app_id, [])
    @w.time = Time.utc(2026, 12, 1, 9)
    @jobs.figures
    @w.time = Time.utc(2026, 12, 1, 10)
    @jobs.figures
    @w.time = Time.utc(2026, 12, 2, 0, 5)
    @jobs.figures
    assert_equal [Time.utc(2026, 11, 30), Time.utc(2026, 12, 1)], windows.drop(1).map(&:first)
  end

  # Recovery reaches back at most FIGURE_REACH_DAYS dates before today,
  # all inside the router log group's 14 days (data.yaml): a first fold,
  # or one after a longer outage, reads from there.
  def test_a_fold_reaches_back_no_further_than_the_router_lines_are_kept
    app_id = @w.deploy!["app"]["app_id"]
    windows = visits_for(app_id, [])
    @w.time = Time.utc(2026, 11, 1, 9)
    @jobs.figures
    @w.time = Time.utc(2026, 12, 1, 23, 59)
    @jobs.figures
    assert_equal Time.utc(2026, 12, 1) - (Hosting::Jobs::FIGURE_REACH_DAYS * 86_400), windows.last.first
    assert_operator Time.utc(2026, 12, 1, 23, 59) - windows.last.first, :<, 14 * 86_400
  end

  # Two apps, and every write of the first one's figures meets another
  # transaction (Busy). The second app's day and summary are written, the
  # sweep still runs, and the invocation fails at the end so its alarm
  # fires. A conflict that clears on a later try is written.
  def two_apps_for_figures
    first = @w.deploy!["app"]["app_id"]
    @w.accounts.limits[World::ACCOUNT] = 3
    second = @w.deploy!(task: "00000000-0000-4000-8000-000000000402", action: "00000000-0000-4000-8000-000000000401")["app"]["app_id"]
    @w.logs.rows["datefloor"] = [first, second].map do |app_id|
      { "app" => app_id, "day" => "2026-12-01 00:00:00.000", "views" => "4", "wakeups" => "1", "errors" => "2" }
    end
    [first, second]
  end

  def busy_for(app_id, times, summary: times)
    kv = @w.kv
    write_all = kv.method(:write_all)
    update = kv.method(:update)
    left = { day: times, summary: summary }
    kv.define_singleton_method(:write_all) do |writes, **options|
      if writes.any? { |write| write[:put] == :figures && write[:item]["app_id"] == app_id } && left[:day].positive?
        left[:day] -= 1
        raise Hosting::Busy
      end
      write_all.call(writes, **options)
    end
    kv.define_singleton_method(:update) do |table, key, **options|
      if key["pk"] == "APP##{app_id}" && options[:set]&.key?("figures") && left[:summary].positive?
        left[:summary] -= 1
        raise Hosting::Busy
      end
      update.call(table, key, **options)
    end
    -> { kv.define_singleton_method(:write_all, write_all) && kv.define_singleton_method(:update, update) }
  end

  def test_figures_meeting_a_conflict_on_one_app_go_on_and_fail_at_the_end
    first, second = two_apps_for_figures
    restore = busy_for(first, Float::INFINITY)
    swept = false
    sweep = @jobs.method(:sweep)
    @jobs.define_singleton_method(:sweep) do
      swept = true
      sweep.call
    end
    error = assert_raises(RuntimeError) { @jobs.figures }
    restore.call
    assert_match(/#{first}/, error.message)
    assert swept, "the sweep ran"
    assert_empty @w.store.days(first)
    assert_equal 1, @w.store.days(second).length
    refute_nil @w.store.app(second)["figures"]
    assert(@w.lines.any? { |line| line["event"] == "figures_write_busy" && line["app_id"] == first })
  end

  # The first app's daily row keeps meeting another write, but its
  # summary write would go through: the summary it had stays, never one
  # stamped as of now without the day that was not written. The other
  # app's figures are written, and the run fails at the end.
  def test_an_app_whose_day_was_not_written_keeps_its_summary
    first, second = two_apps_for_figures
    @w.logs.rows["count_distinct"] = [first, second].map { |app_id| { "app" => app_id, "visitors" => "3" } }
    @w.store.update_app_figures(first, { "figures" => { "as_of" => "2026-11-30T00:00:00Z", "views_7d" => 9, "visitors_7d" => 1 } })
    restore = busy_for(first, Float::INFINITY, summary: 0)
    assert_raises(RuntimeError) { @jobs.figures }
    restore.call
    assert_equal({ "as_of" => "2026-11-30T00:00:00Z", "views_7d" => 9, "visitors_7d" => 1 }, @w.store.app(first)["figures"])
    assert_equal [4, 3], @w.store.app(second)["figures"].values_at("views_7d", "visitors_7d")
  end

  # A summary counts the daily rows the same run just wrote, though an
  # eventually consistent read of the figures table does not see them yet.
  def test_a_summary_counts_the_days_its_run_wrote_through_a_lagging_read
    first, = two_apps_for_figures
    @w.kv.lag!(:figures)
    @jobs.figures
    @w.kv.settle!
    assert_equal [4, 1, 2], @w.store.app(first)["figures"].values_at("views_7d", "wake_ups_7d", "server_errors_7d")
  end

  def test_figures_meeting_a_conflict_that_clears_are_written
    first, = two_apps_for_figures
    restore = busy_for(first, 2)
    started = @w.time
    @jobs.figures
    restore.call
    assert_equal 1, @w.store.days(first).length
    refute_nil @w.store.app(first)["figures"]
    assert_operator @w.time - started, :>, 0, "it paused before trying again"
  end

  private

  # With the router quiet: app_requests for GUARD_ACTIVE_SECONDS after
  # app code ran, then draining, then quiet.
  def assert_guard_paths_from(ran)
    @w.metrics.database_state = :awake
    {
      Hosting::Jobs::GUARD_ACTIVE_SECONDS => "app_requests",
      Hosting::Jobs::GUARD_ACTIVE_SECONDS + 1 => "draining",
      Hosting::Jobs::GUARD_DRAIN_SECONDS + 1 => "quiet"
    }.each do |after, path|
      @w.time = ran + after
      @w.lines.clear
      @jobs.database_guard
      assert_equal({ "event" => "database_guard", "path" => path }, @w.lines.first, "#{after} seconds after")
    end
  end
end
