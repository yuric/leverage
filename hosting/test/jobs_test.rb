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
    @jobs.database_guard
    assert_match(/pg_terminate_backend.*usename LIKE 'app\\_%'.*interval '60 seconds'/, @w.database.statements.sole)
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
    assert @w.store.app(app_id)["database_full"]
    assert_includes @w.database.statements, "ALTER ROLE app_#{app_id} CONNECTION LIMIT 0"
    _, body = @w.call("GET", "/v1/workspaces/#{World::WORKSPACE}/tasks/#{World::TASK}/app")
    assert body["app"]["database_full"]

    # A deploy of a full app keeps its connection limit at 0.
    @w.database.statements.clear
    @w.deploy!(digest: World::OTHER_DIGEST)
    assert_includes @w.database.statements, "ALTER ROLE app_#{app_id} CONNECTION LIMIT 0"

    @w.database.sizes["app_#{app_id}"] = 1000
    @jobs.figures
    refute @w.store.app(app_id)["database_full"]
    assert_includes @w.database.statements, "ALTER ROLE app_#{app_id} CONNECTION LIMIT 5"
  end
end
