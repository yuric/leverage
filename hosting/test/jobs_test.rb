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

  def test_salts_cover_this_week_and_the_next_and_expire
    @jobs.rotate_salt
    this_week = @w.store.salt("2026-W49")
    assert_equal 32, this_week["salt"].unpack1("m0").bytesize
    assert_equal (Time.utc(2026, 12, 9, 10)).to_i, this_week["ttl"]
    refute_nil @w.store.salt("2026-W50")
    @jobs.rotate_salt
    assert_equal this_week, @w.store.salt("2026-W49"), "a week's salt is never replaced"
  end

  def test_the_database_guard_runs_only_while_the_cluster_is_awake
    @w.metrics.database_state = :asleep
    assert_equal 0, @jobs.database_guard
    assert_empty @w.database.statements
    @w.metrics.database_state = :unknown
    assert_equal 0, @jobs.database_guard, "an unreadable cluster is never taken for an awake one"
    assert_empty @w.database.statements
    @w.metrics.database_state = :awake
    started = @w.time
    @jobs.database_guard
    sizes, *passes = @w.database.statements
    assert_match(/pg_database_size/, sizes)
    assert_equal 4, passes.length, "four passes in the minute"
    passes.each { |sql| assert_match(/pg_terminate_backend.*usename LIKE 'app\\_%'.*interval '30 seconds'/, sql) }
    assert_equal 42, @w.time - started, "14 seconds apart, within the function's 55 seconds"
  end

  # Gate 4: the guard ends statements past the 25-second timeout plus a
  # margin, which the login may have turned off for its session.
  def test_the_guard_ends_statements_past_the_timeout_the_login_could_override
    assert_equal 30, Hosting::AppDatabase::GUARD_SECONDS
    assert_operator Hosting::AppDatabase::GUARD_SECONDS, :>, Hosting::AppDatabase::STATEMENT_SECONDS
    assert_operator Hosting::Jobs::GUARD_PAUSE * (Hosting::Jobs::GUARD_PASSES - 1), :<=, Hosting::Jobs::GUARD_BUDGET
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
    closing = [
      "ALTER ROLE #{login} CONNECTION LIMIT 0",
      "ALTER DATABASE #{login} SET default_transaction_read_only = on",
      "REVOKE CONNECT, CREATE, TEMPORARY ON DATABASE #{login} FROM #{login}",
      "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'"
    ]
    assert_equal closing, @w.database.statements[1, 4], "in this order: no new session, read-only, then the open ones end"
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
    assert_includes @w.database.statements, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'"
    _, body = @w.call("GET", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app")
    assert body["app"]["database_full"]

    # A deploy of a full app keeps it closed.
    @w.database.statements.clear
    @w.deploy!(digest: World::OTHER_DIGEST)
    assert_includes @w.database.statements, "ALTER ROLE #{login} CONNECTION LIMIT 0"
    assert_includes @w.database.statements, "REVOKE CONNECT, CREATE, TEMPORARY ON DATABASE #{login} FROM #{login}"
    refute @w.database.statements.any? { |sql| sql.start_with?("GRANT") }

    @w.database.statements.clear
    @w.database.sizes["app_#{app_id}"] = 1000
    @jobs.figures
    refute @w.store.app(app_id)["database_full"]
    assert_equal ["GRANT CONNECT, CREATE, TEMPORARY ON DATABASE #{login} TO #{login}",
                  "ALTER DATABASE #{login} RESET default_transaction_read_only",
                  "ALTER ROLE #{login} CONNECTION LIMIT 5"], @w.database.statements.drop(1)
  end
end
