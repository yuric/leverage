require "test_helper"
require_relative "../support/http_calls"

# FR-168's speed bar (docs/analytics/PRD.md, "Speed seed" and Decisions 6):
# over All time and All projects, the read answers within 2 seconds at the
# 95th percentile, timed over 100 reads after 5 untimed ones, on one
# workspace with 10 projects, 20 seats, 6 credentials and 10,000 tasks
# spread over 365 days, every one Done, each with 40 events, 12 steps, 4
# rule checks with one attempt and one job each, 3 cost.reported events and
# one review, and one Needs you item for every tenth task: 400,000 events.
#
# The seed is written by set-based SQL and committed, as the read is timed
# against committed rows: rows a test's own transaction wrote through many
# savepoints are slow to read for reasons of the test, not of the read
# (PostgreSQL checks each one against the transaction's subtransactions).
# Like every CommittingTestCase, it leaves its workspace behind in the test
# database. The full seed and the 105 reads take minutes, so they run only
# with LEVERAGE_ANALYTICS_SPEED=1:
#
#   docker compose run --rm -e LEVERAGE_ANALYTICS_SPEED=1 api bin/rails test test/queries/analytics_speed_test.rb
#
# Without it, the same seed with 200 tasks checks that the seed and the read
# fit together, and times nothing. Each read, timed or not, is the owner's
# authenticated GET /v1/owner/analytics through the Rails stack, JSON
# included, as the Mac makes it.
class AnalyticsSpeedTest < CommittingTestCase
  include ActionDispatch::IntegrationTest::Behavior
  include HttpCalls
  include OpenapiAssertions

  QUERY = { period: "all_time", time_zone: "America/Los_Angeles" }.freeze
  FULL = ENV["LEVERAGE_ANALYTICS_SPEED"] == "1"
  TASKS = FULL ? 10_000 : 200
  WARM = 5
  TIMED = 100
  BAR = 2.0

  # The 40 events of one task, one a minute, in order. job.* and check.*
  # name the task's four jobs and checks by their number (1 to 4).
  EVENTS = [
    "task.created", "task.contract_changed",
    *Array.new(4, "check.queued"), *Array.new(4, "job.queued"), *Array.new(4, "job.claimed"),
    *Array.new(4, "check.finished"), *Array.new(4, "job.finished"),
    "task.ready", "task.claimed", "task.briefing_acknowledged", "criterion.started", "criterion.passed",
    "criterion.started", "criterion.passed", "cost.reported", "task.submitted", "review.started", "cost.reported",
    "review.passed", "cost.reported", "evidence.attached", "comment.added", "comment.added", "task.done", "comment.added"
  ].freeze
  # The 12 steps, each [kind, class, first minute, last minute].
  STEPS = [
    %w[wait_contract waiting 0 2], %w[check rule_check 2 22], %w[wait_ready waiting 22 23], %w[briefing working 23 24],
    %w[build working 24 26], %w[build working 26 28], %w[finish working 28 30], %w[wait_review waiting 30 31],
    %w[review working 31 33], %w[wait_owner waiting 33 34], %w[review working 34 36], %w[finish working 36 38]
  ].freeze

  test "the owner's HTTP read over All time meets the speed bar on the seed" do
    as_of = seed(scenario)
    assert_equal TASKS * EVENTS.size, Event.where(workspace_id: scenario.workspace_id).where.not(task_id: nil).count

    token = scenario.owner_token
    read = lambda do
      call("get_analytics", token: token, query: QUERY)
      assert_response :ok
      response.parsed_body
    end
    answer = read.call
    assert_matches_component("Analytics", answer)
    assert_equal TASKS, answer.dig("throughput", "done")
    assert_equal TASKS * 3, answer.dig("spend", "by_work").sum { |row| row.fetch("tokens") } / 100
    assert_equal 4, answer.dig("rule_checks", "rules").size
    assert as_of
    return unless FULL

    (WARM - 1).times { read.call }
    # As in the directing reads benchmark, the clock stops when the response
    # returns; checking and parsing it are not part of the read.
    times = Array.new(TIMED) do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      call("get_analytics", token: token, query: QUERY)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_response :ok
      assert_equal TASKS, response.parsed_body.dig("throughput", "done")
      elapsed
    end.sort
    p95 = times.fetch((0.95 * TIMED).ceil - 1)
    puts format("\nanalytics speed over HTTP: %d tasks, %d events; p50 %.3f s, p95 %.3f s, max %.3f s",
      TASKS, Event.where(workspace_id: scenario.workspace_id).count, times.fetch(TIMED / 2 - 1), p95, times.last)
    assert_operator p95, :<, BAR
  end

  # Writes the seed and returns the time its last task was done.
  def seed(scenario)
    workspace_id = scenario.workspace_id
    credentials = Array.new(6) { |n| scenario.credential(name: "Seed login #{n + 1}") }
    builders = Array.new(10) { |n| scenario.seat(role: "builder", credential: credentials[n % 6], name: "Builder #{n + 1}") }
    reviewers = Array.new(5) { |n| scenario.seat(role: "reviewer", credential: credentials[n % 6], name: "Reviewer #{n + 1}") }
    orchestrators = Array.new(5) { |n| scenario.orchestrator(credential: credentials[n % 6], name: "Orchestrator #{n + 1}") }
    projects = Array.new(10) { |n| scenario.project(name: "Seed project #{n + 1}") }
    rules = Array.new(4) { |n| scenario.rule(name: "Seed rule #{n + 1}") }
    versions = rules.map { |rule| RuleVersion.find_by!(rule_id: rule.id, version: rule.current_version).id }
    first_seq = Workspace.find(workspace_id).last_seq
    end_at = Time.current.utc.change(usec: 0)
    binds = {
      w: workspace_id, n: TASKS, first_seq: first_seq, end_at: end_at.iso8601, owner: scenario.owner.id,
      projects: "{#{projects.map(&:id).join(",")}}", builders: "{#{builders.map(&:id).join(",")}}",
      reviewers: "{#{reviewers.map(&:id).join(",")}}", orchestrators: "{#{orchestrators.map(&:id).join(",")}}",
      credentials: "{#{credentials.map(&:id).join(",")}}", rules: "{#{rules.map(&:id).join(",")}}",
      versions: "{#{versions.join(",")}}", types: "{#{EVENTS.join(",")}}"
    }
    connection = ActiveRecord::Base.lease_connection
    run = ->(sql) { connection.execute(ActiveRecord::Base.sanitize_sql_array([ sql, binds ])) }
    # One transaction: a task row needs an event of its own in the same
    # transaction (tasks_insert_requires_event).
    ActiveRecord::Base.transaction { write_rows(run) }
    connection.execute("ANALYZE")
    end_at
  end

  def write_rows(run)
    run.call(<<~SQL)
      CREATE TEMP TABLE seed_tasks ON COMMIT DROP AS
      SELECT i, gen_random_uuid() AS id,
        CAST(:end_at AS timestamptz) - interval '365 days' + (interval '365 days' - interval '1 hour') * i / :n AS created_at,
        (CAST(:projects AS uuid[]))[1 + i % 10] AS project_id,
        (CAST(:builders AS uuid[]))[1 + i % 10] AS builder_id,
        (CAST(:reviewers AS uuid[]))[1 + i % 5] AS reviewer_id,
        (CAST(:orchestrators AS uuid[]))[1 + i % 5] AS orchestrator_id,
        (CAST(:credentials AS uuid[]))[1 + i % 6] AS credential_id,
        gen_random_uuid() AS review_id, gen_random_uuid() AS criterion_id
      FROM generate_series(0, :n - 1) AS i
    SQL
    run.call(<<~SQL)
      CREATE TEMP TABLE seed_jobs ON COMMIT DROP AS
      SELECT t.i, j, gen_random_uuid() AS id, gen_random_uuid() AS check_id FROM seed_tasks t, generate_series(1, 4) AS j
    SQL
    run.call(<<~SQL)
      INSERT INTO tasks (id, workspace_id, project_id, title, state, round, builder_seat_id)
      SELECT id, :w, project_id, 'Seed task ' || i, 'done', 0, builder_id FROM seed_tasks
    SQL
    run.call(<<~SQL)
      INSERT INTO criteria (id, workspace_id, task_id, position, text, kind, state)
      SELECT criterion_id, :w, id, 1, 'Seed criterion', 'build', 'passed' FROM seed_tasks
    SQL
    run.call(<<~SQL)
      INSERT INTO reviews (id, workspace_id, task_id, round, reviewer_seat_id, verdict, credential_id)
      SELECT review_id, :w, id, 0, reviewer_id, 'passed', credential_id FROM seed_tasks
    SQL
    run.call(<<~SQL)
      INSERT INTO jobs (id, workspace_id, kind, task_id, project_id, target_kind, target_id, seat_role, claimed_by_seat_id,
        state, queued_at, claimed_at, finished_at, tokens, spend, credential_id)
      SELECT j.id, :w, 'rule_check', t.id, t.project_id, 'task', t.id, 'orchestrator', t.orchestrator_id, 'finished',
        t.created_at + interval '1 minute' * (5 + j.j), t.created_at + interval '1 minute' * (9 + j.j),
        t.created_at + interval '1 minute' * (17 + j.j), 100, 0, t.credential_id
      FROM seed_jobs j JOIN seed_tasks t ON t.i = j.i
    SQL
    run.call(<<~SQL)
      INSERT INTO rule_checks (id, workspace_id, task_id, project_id, rule_id, rule_version_id, hook, round, input_hash, result,
        created_at)
      SELECT j.check_id, :w, t.id, t.project_id, (CAST(:rules AS uuid[]))[j.j], (CAST(:versions AS uuid[]))[j.j],
        'task.before_ready', 0, md5(j.check_id::text), 'passed', t.created_at + interval '1 minute' * (1 + j.j)
      FROM seed_jobs j JOIN seed_tasks t ON t.i = j.i
    SQL
    run.call(<<~SQL)
      INSERT INTO rule_check_attempts (workspace_id, rule_check_id, attempt_number, job_id, checker_seat_id, queued_at,
        started_at, finished_at)
      SELECT :w, j.check_id, 1, j.id, t.orchestrator_id, t.created_at + interval '1 minute' * (1 + j.j),
        t.created_at + interval '1 minute' * (9 + j.j), t.created_at + interval '1 minute' * (13 + j.j)
      FROM seed_jobs j JOIN seed_tasks t ON t.i = j.i
    SQL
    run.call(<<~SQL)
      INSERT INTO events (workspace_id, seq, at, effective_at, type, schema_version, actor_kind, actor_id, project_id, task_id,
        round, subject_kind, subject_id, payload)
      SELECT :w, :first_seq + t.i * 40 + k + 1, t.created_at + interval '1 minute' * k, t.created_at + interval '1 minute' * k,
        e.type, CASE WHEN e.type = 'task.created' THEN 3 ELSE 1 END,
        CASE WHEN e.type IN ('task.created', 'comment.added') THEN 'owner'
          WHEN e.type IN ('job.claimed', 'job.finished') THEN 'seat'
          WHEN e.type IN ('review.started', 'review.passed') OR (e.type = 'cost.reported' AND k = 32) THEN 'seat'
          WHEN e.type LIKE 'check.%' OR e.type = 'job.queued' OR e.type IN ('task.ready', 'task.done', 'task.contract_changed') THEN 'app'
          ELSE 'seat' END,
        CASE WHEN e.type IN ('task.created', 'comment.added') THEN CAST(:owner AS uuid)
          WHEN e.type IN ('job.claimed', 'job.finished') OR (e.type = 'cost.reported' AND k = 34) THEN t.orchestrator_id
          WHEN e.type IN ('review.started', 'review.passed') OR (e.type = 'cost.reported' AND k = 32) THEN t.reviewer_id
          WHEN e.type LIKE 'check.%' OR e.type = 'job.queued' OR e.type IN ('task.ready', 'task.done', 'task.contract_changed') THEN NULL
          ELSE t.builder_id END,
        t.project_id, t.id, 0,
        CASE WHEN e.type LIKE 'job.%' OR (e.type = 'cost.reported' AND k = 34) THEN 'job'
          WHEN e.type LIKE 'check.%' THEN 'rule_check'
          WHEN e.type IN ('review.started', 'review.passed') OR (e.type = 'cost.reported' AND k = 32) THEN 'review'
          WHEN e.type LIKE 'criterion.%' THEN 'criterion' END,
        CASE WHEN e.type LIKE 'job.%' OR (e.type = 'cost.reported' AND k = 34) THEN jb.id
          WHEN e.type LIKE 'check.%' THEN jb.check_id
          WHEN e.type IN ('review.started', 'review.passed') OR (e.type = 'cost.reported' AND k = 32) THEN t.review_id
          WHEN e.type LIKE 'criterion.%' THEN t.criterion_id END,
        CASE e.type
          WHEN 'task.created' THEN jsonb_build_object('state', 'backlog', 'added_action_ids', '[]'::jsonb,
            'imaginarium_entry', NULL, 'added_criterion_ids', '[]'::jsonb)
          WHEN 'task.claimed' THEN jsonb_build_object('seat_id', t.builder_id, 'credential_id', t.credential_id, 'model', NULL)
          WHEN 'review.started' THEN jsonb_build_object('credential_id', t.credential_id, 'model', NULL)
          WHEN 'job.claimed' THEN jsonb_build_object('credential_id', t.credential_id, 'model', NULL)
          WHEN 'cost.reported' THEN jsonb_build_object('tokens', 100, 'spend', 0.01)
          ELSE '{}'::jsonb END
      FROM seed_tasks t
      CROSS JOIN LATERAL unnest(CAST(:types AS text[])) WITH ORDINALITY AS e(type, ord)
      CROSS JOIN LATERAL (SELECT CAST(e.ord AS integer) - 1 AS k) kk
      LEFT JOIN seed_jobs jb ON jb.i = t.i AND jb.j = CASE
        WHEN e.type LIKE 'check.%' OR e.type LIKE 'job.%' THEN 1 + (k - 2) % 4
        WHEN e.type = 'cost.reported' AND k = 34 THEN 1 END
    SQL
    run.call(<<~SQL)
      UPDATE workspaces SET last_seq = :first_seq + :n * 40 WHERE id = :w
    SQL
    steps = STEPS.map { |kind, step_class, from, to| "('#{kind}', '#{step_class}', #{from}, #{to})" }.join(", ")
    run.call(<<~SQL)
      INSERT INTO task_steps (workspace_id, task_id, round, kind, step_class, subject_kind, subject_id, seat_id, opened_at,
        closed_at, opening_event_id, closing_event_id)
      SELECT :w, t.id, 0, s.kind, s.step_class,
        CASE WHEN s.kind = 'build' AND s.from_minute = 24 THEN 'criterion' END,
        CASE WHEN s.kind = 'build' AND s.from_minute = 24 THEN t.criterion_id END,
        CASE WHEN s.step_class = 'working' AND s.kind <> 'review' THEN t.builder_id WHEN s.kind = 'review' THEN t.reviewer_id END,
        t.created_at + interval '1 minute' * s.from_minute, t.created_at + interval '1 minute' * s.to_minute, e.id, e.id
      FROM seed_tasks t
      CROSS JOIN (VALUES #{steps}) AS s(kind, step_class, from_minute, to_minute)
      JOIN events e ON e.workspace_id = :w AND e.seq = :first_seq + t.i * 40 + 1
    SQL
    run.call(<<~SQL)
      INSERT INTO inbox_items (workspace_id, kind, about_kind, about_id, choices, facts, state, opened_at, resolved_at,
        resolved_by_kind)
      SELECT :w, 'past_round_limit', 'task', id, '[]'::jsonb, '{}'::jsonb, 'resolved', created_at + interval '33 minutes',
        created_at + interval '34 minutes', 'owner'
      FROM seed_tasks WHERE i % 10 = 0
    SQL
  end
end
