require "test_helper"
require_relative "../support/analytics_world"

# Reads::Analytics on hand-built logs (FR-155 to FR-169; docs/analytics/PRD.md
# "Done when"): each test writes rows at chosen times and checks a figure
# against the value worked out by hand. The read runs at a fixed as_of,
# Wednesday 17 March 2027, 12:00 in Los Angeles (19:00 UTC), three days
# after the clocks went forward on Sunday 14 March.
#
# Period starts in America/Los_Angeles at that as_of:
#
#   Today         2027-03-17T07:00Z (midnight PDT)
#   Last 7 days   2027-03-11T08:00Z (midnight PST, 11 March)
#   Last 30 days  2027-02-16T08:00Z
class AnalyticsQueryTest < ActiveSupport::TestCase
  include OpenapiAssertions

  A = Leverage::Reads::Analytics
  ZONE = "America/Los_Angeles".freeze
  AS_OF = AnalyticsWorld.t("2027-03-17T19:00:00Z")
  HOUR = 3600

  setup { @world = AnalyticsWorld.new }

  attr_reader :world

  def t(text) = AnalyticsWorld.t(text)

  def read(period = "all_time", project_id: nil, as_of: AS_OF, figure: nil, value: nil)
    answer = A.call(world.workspace_id, period: period, time_zone: ZONE, project_id: project_id, as_of: as_of,
      figure: figure, value: value)
    assert_matches_component(figure ? "AnalyticsTaskList" : "Analytics", answer)
    answer
  end

  # --- medians ----------------------------------------------------------------

  test "nearest-rank median and 90th percentile of 1, 2, 3 and 10 values, and a dash for none" do
    n = A::Numbers
    assert_equal({ count: 1, median_seconds: 7.0, p90_seconds: 7.0 }, n.durations_of([ 7 ]))
    assert_equal({ count: 2, median_seconds: 1.0, p90_seconds: 2.0 }, n.durations_of([ 2, 1 ]))
    assert_equal({ count: 3, median_seconds: 2.0, p90_seconds: 3.0 }, n.durations_of([ 3, 1, 2 ]))
    assert_equal({ count: 10, median_seconds: 5.0, p90_seconds: 9.0 }, n.durations_of((1..10).to_a.reverse))
    assert_equal({ count: 0, median_seconds: nil, p90_seconds: nil }, n.durations_of([]))
  end

  test "a time zone is a name in PostgreSQL's pg_timezone_names, read once and kept" do
    known = ActiveRecord::Base.lease_connection.select_values("SELECT name FROM pg_timezone_names")
    assert_equal known.to_set, A.time_zone_names
    assert_same A.time_zone_names, A.time_zone_names
    %w[America/Los_Angeles UTC Asia/Kolkata].each { |zone| assert A.time_zone?(zone), zone }
    [ "Mars/Olympus", "America/Nowhere", "+05:00", "", nil, "x" * 65 ].each { |zone| refute A.time_zone?(zone), zone.inspect }
  end

  # --- periods ----------------------------------------------------------------

  test "Today starts at midnight in Los Angeles, Last 7 days has 7 day buckets ending today, across the change of clocks" do
    # 07:30Z on 14 March is 23:30 PST on the 13th; 08:30Z is 00:30 PST on
    # the 14th; 06:30Z on the 15th is 23:30 PDT on the 14th; 06:30Z on the
    # 17th is 23:30 PDT on the 16th; 07:30Z on the 17th is today.
    %w[2027-03-14T07:30:00Z 2027-03-14T08:30:00Z 2027-03-15T06:30:00Z 2027-03-17T06:30:00Z
       2027-03-17T07:30:00Z].each { |at| world.task(at: t(at)) }

    today = read("today")
    assert_equal "2027-03-17T07:00:00.000000Z", today.dig(:meta, :period_start)
    assert_equal AS_OF.utc.iso8601(6), today.dig(:meta, :period_end)
    assert_equal 1, today.dig(:throughput, :added, :total)
    assert_equal [ "2027-03-17" ], today.dig(:throughput, :buckets).map { |bucket| bucket.fetch(:start) }

    week = read("last_7_days")
    assert_equal "2027-03-11T08:00:00.000000Z", week.dig(:meta, :period_start)
    assert_equal "day", week.dig(:meta, :bucket)
    assert_equal({ "2027-03-11" => 0, "2027-03-12" => 0, "2027-03-13" => 1, "2027-03-14" => 2, "2027-03-15" => 0,
                   "2027-03-16" => 1, "2027-03-17" => 1 },
      week.dig(:throughput, :buckets).to_h { |bucket| [ bucket.fetch(:start), bucket.fetch(:added) ] })
    assert_equal "2027-02-16T08:00:00.000000Z", read("last_30_days").dig(:meta, :period_start)
  end

  test "periods over 31 days are counted by week, each from its Monday in the time zone" do
    %w[2027-03-14T07:30:00Z 2027-03-14T08:30:00Z 2027-03-15T06:30:00Z 2027-03-17T06:30:00Z
       2027-03-17T07:30:00Z].each { |at| world.task(at: t(at)) }

    quarter = read("last_90_days")
    assert_equal "week", quarter.dig(:meta, :bucket)
    starts = quarter.dig(:throughput, :buckets).map { |bucket| Date.iso8601(bucket.fetch(:start)) }
    assert starts.all?(&:monday?), starts.inspect
    assert_equal [ Date.new(2026, 12, 14), Date.new(2027, 3, 15) ], [ starts.first, starts.last ]
    added = quarter.dig(:throughput, :buckets).to_h { |bucket| [ bucket.fetch(:start), bucket.fetch(:added) ] }
    assert_equal [ 3, 2 ], added.values_at("2027-03-08", "2027-03-15")
    assert_equal "week", read.dig(:meta, :bucket)
    assert_nil read.dig(:meta, :period_start)
  end

  test "a step across the period's start counts for its part inside, and an open step to the time of the read" do
    builder = world.scenario.seat(role: "builder", name: "Builder")
    task = world.task(at: t("2027-03-10T08:00:00Z"), state: "working")
    world.step(task, "wait_contract", t("2027-03-10T08:00:00Z"), t("2027-03-11T20:00:00Z"))
    world.step(task, "build", t("2027-03-11T20:00:00Z"), nil, seat: builder)

    week = read("last_7_days").fetch(:time)
    assert_equal({ "wait_contract" => 12 * HOUR, "build" => 143 * HOUR },
      week.fetch(:by_kind).to_h { |row| [ row.fetch(:step_kind), row.fetch(:seconds) ] })
    assert_equal 155 * HOUR, week.fetch(:total_seconds)
    assert_equal 36 * HOUR, read.dig(:time, :by_kind).find { |row| row.fetch(:step_kind) == "wait_contract" }.fetch(:seconds)

    progress = read("today").fetch(:work_in_progress)
    assert_equal [ 1, [ { step_kind: "build", tasks: 1 } ] ], progress.values_at(:tasks, :by_kind)
    assert_equal [ "build", "2027-03-11T20:00:00.000000Z", 143.0 * HOUR ],
      progress.fetch(:open_steps).sole.values_at(:step_kind, :opened_at, :seconds)
    assert_equal [ task.id ], read("today", figure: "work_in_progress").fetch(:tasks).map { |row| row.dig(:task, :task_id) }
  end

  test "work in progress: the total, the counts by kind and the drill-down agree, Ideas and Backlog included" do
    builder = world.scenario.seat(role: "builder", name: "Builder")
    idea = world.task(at: t("2027-03-01T00:00:00Z"), state: "ideas", ideas: true)
    world.step(idea, "idea", t("2027-03-01T00:00:00Z"), nil)
    backlog = world.task(at: t("2027-03-02T00:00:00Z"))
    world.step(backlog, "wait_contract", t("2027-03-02T00:00:00Z"), nil)
    working = world.task(at: t("2027-03-03T00:00:00Z"), state: "working")
    world.step(working, "wait_ready", t("2027-03-03T00:00:00Z"), t("2027-03-04T00:00:00Z"))
    world.step(working, "build", t("2027-03-04T00:00:00Z"), nil, seat: builder)
    done = world.task(at: t("2027-03-03T00:00:00Z"), state: "done")
    world.step(done, "build", t("2027-03-03T00:00:00Z"), t("2027-03-04T00:00:00Z"), seat: builder)
    # A task with no open step (its steps were never recorded) has no kind
    # to count under, so it is in none of the three.
    world.task(at: t("2027-03-01T00:00:00Z"))

    progress = read("today").fetch(:work_in_progress)
    listed = read("today", figure: "work_in_progress").fetch(:tasks).map { |row| row.dig(:task, :task_id) }
    assert_equal 3, progress.fetch(:tasks)
    assert_equal progress.fetch(:tasks), progress.fetch(:by_kind).sum { |row| row.fetch(:tasks) }
    assert_equal [ idea.id, backlog.id, working.id ], listed
    assert_equal({ "idea" => 1, "wait_contract" => 1, "build" => 1 },
      progress.fetch(:by_kind).to_h { |row| [ row.fetch(:step_kind), row.fetch(:tasks) ] })
    progress.fetch(:by_kind).each do |row|
      assert_equal row.fetch(:tasks),
        read("today", figure: "work_in_progress", value: row.fetch(:step_kind)).fetch(:tasks).size
    end
  end

  test "a rule check counts by its first attempt's queued time, or its created_at with no attempt" do
    rule = world.scenario.rule(name: "A made-up rule")
    task = world.task(at: t("2027-03-01T00:00:00Z"))
    # Queued before Last 7 days, finished inside it: not in the period.
    world.check(task, rule: rule, attempts: [ [ t("2027-03-10T08:00:00Z"), t("2027-03-10T08:00:10Z"), t("2027-03-11T10:00:00Z") ] ])
    # No attempt, created inside: counted, unfinished.
    world.check(task, rule: rule, created: t("2027-03-12T00:00:00Z"), result: nil)
    world.check(task, rule: rule,
      attempts: [ [ t("2027-03-12T00:00:00Z"), t("2027-03-12T00:00:30Z"), t("2027-03-12T00:01:30Z") ] ])
    # Created before Last 7 days, first queued inside it: counted.
    world.check(task, rule: rule, created: t("2027-03-10T22:00:00Z"), result: "failed",
      attempts: [ [ t("2027-03-11T09:00:00Z"), t("2027-03-11T09:00:10Z"), t("2027-03-11T09:00:20Z") ] ])

    row = read("last_7_days").dig(:rule_checks, :rules).sole
    assert_equal [ rule.id, "A made-up rule", false ], row.fetch(:rule).values_at(:rule_id, :name, :removed)
    assert_equal [ 2, 20.0, 35.0 ], row.values_at(:attempts, :average_queue_seconds, :average_run_seconds)
    assert_equal({ "passed" => 1, "unfinished" => 1, "failed" => 1 },
      row.fetch(:results).to_h { |r| [ r.fetch(:result), r.fetch(:count) ] })

    all = read.dig(:rule_checks, :rules).sole
    first_run = t("2027-03-11T10:00:00Z").to_r - t("2027-03-10T08:00:10Z").to_r
    assert_equal [ 3, (50r / 3).round(6).to_f, ((first_run + 70) / 3).round(6).to_f ],
      all.values_at(:attempts, :average_queue_seconds, :average_run_seconds)
  end

  test "a rule's tokens and spend are its check jobs' cost.reported, the same as Spend's rule_check work" do
    rule = world.scenario.rule
    task = world.task(at: t("2027-03-01T00:00:00Z"))
    job = world.job(kind: "rule_check", task: task, at: t("2027-03-12T00:00:00Z"))
    world.check(task, rule: rule, attempts: [ [ t("2027-03-12T00:00:00Z"), t("2027-03-12T00:00:01Z"), t("2027-03-12T00:00:02Z"), job ] ])
    world.cost(at: t("2027-03-12T00:00:02Z"), task: task, subject: [ "job", job.id ], tokens: 300, spend: 0.25)
    world.cost(at: t("2027-03-12T00:00:03Z"), task: task, subject: [ "job", job.id ], tokens: 100, spend: 0.05)

    answer = read("last_7_days")
    row = answer.dig(:rule_checks, :rules).sole
    work = answer.dig(:spend, :by_work).find { |entry| entry.fetch(:work) == "rule_check" }
    assert_equal [ 400, 0.3 ], row.values_at(:tokens, :spend)
    assert_equal [ 400, 0.3 ], work.values_at(:tokens, :spend)
  end

  test "over All time a rule's spend equals Spend's rule_check work; a shorter period can split a check from its report" do
    rule = world.scenario.rule
    task = world.task(at: t("2027-03-01T00:00:00Z"))
    job = world.job(kind: "rule_check", task: task, at: t("2027-03-05T00:00:00Z"))
    world.check(task, rule: rule, attempts: [ [ t("2027-03-05T00:00:00Z"), t("2027-03-05T00:00:01Z"), t("2027-03-05T00:00:02Z"), job ] ])
    world.cost(at: t("2027-03-05T00:00:02Z"), task: task, subject: [ "job", job.id ], tokens: 300, spend: 0.25)
    world.cost(at: t("2027-03-12T00:00:00Z"), task: task, subject: [ "job", job.id ], tokens: 100, spend: 0.05)

    rule_check_work = ->(answer) { answer.dig(:spend, :by_work).find { |entry| entry.fetch(:work) == "rule_check" } }
    all_time = read
    assert_equal [ 400, 0.3 ], all_time.dig(:rule_checks, :rules).sole.values_at(:tokens, :spend)
    assert_equal [ 400, 0.3 ], rule_check_work.call(all_time).values_at(:tokens, :spend)

    week = read("last_7_days")
    assert_empty week.dig(:rule_checks, :rules)
    assert_equal [ 100, 0.05 ], rule_check_work.call(week).values_at(:tokens, :spend)
  end

  test "a recovery time counts whole in the period of its start, even when it ends after the read's time" do
    login = world.scenario.credential(name: "Login A")
    builder = world.scenario.seat(role: "builder", credential: login)
    task = world.task(at: t("2027-03-01T00:00:00Z"), state: "working")
    criterion = world.criterion(task)
    limit = ->(at) do
      world.event("credential.limit_reached", at: t(at), task: task, actor: :app, subject: [ "credential", login.id ],
        payload: { seat_id: builder.id, review_id: nil, job_id: nil, window: "five_hour", reset_at: nil })
    end
    limit.call("2027-03-10T23:00:00Z")
    world.event("criterion.started", at: t("2027-03-11T09:00:00Z"), task: task, actor: builder, subject: [ "criterion", criterion.id ])
    limit.call("2027-03-12T00:00:00Z")
    world.event("task.claimed", at: t("2027-03-12T00:10:00Z"), task: task, actor: builder,
      payload: { seat_id: builder.id, credential_id: login.id, model: nil })

    # Today, read at 00:05Z on 12 March (16:05 PST on the 11th), starts at
    # 08:00Z on the 11th: the first start is before it, the second inside,
    # and its end at 00:10Z is after the read.
    today = read("today", as_of: t("2027-03-12T00:05:00Z")).dig(:interruptions, :recovery)
    assert_equal [ 0, 1, 0, 0 ], today.values_at(:by_handoff, :by_agent, :by_task_ending, :still_open)
    assert_equal [ 600.0, 600.0 ], [ today.dig(:durations, :median_seconds), today.fetch(:longest_seconds) ]
    assert_equal 2, read.dig(:interruptions, :recovery, :by_agent)
    assert_nil today.fetch(:ceiling_seconds)
  end

  test "a mention interruption follows its billing project and has no recovery time" do
    billing_project = world.scenario.project(name: "Billing project")
    different_project = world.scenario.project(name: "Other project")
    login = world.scenario.credential(name: "Login")
    seat = world.scenario.seat(credential: login)
    world.event("credential.limit_reached", at: t("2027-03-12T01:00:00Z"), actor: :app,
      subject: [ "credential", login.id ], project_id: billing_project.id,
      payload: { seat_id: seat.id, review_id: nil, job_id: nil, mention_attempt_id: SecureRandom.uuid,
        window: "five_hour", reset_at: nil })
    world.event("credential.signed_out", at: t("2027-03-12T02:00:00Z"), actor: :app,
      subject: [ "credential", login.id ], project_id: nil,
      payload: { seat_id: seat.id, review_id: nil, job_id: nil, mention_attempt_id: SecureRandom.uuid })

    selected = read("last_7_days", project_id: billing_project.id).fetch(:interruptions)
    assert_equal 1, selected.fetch(:total)
    assert_equal [ 1, 0 ], selected.fetch(:by_credential).sole.values_at(:limits, :sign_outs)
    assert_equal [ 0, 0, 0, 0 ], selected.fetch(:recovery).values_at(:by_handoff, :by_agent, :by_task_ending, :still_open)
    assert_equal 0, read("last_7_days", project_id: different_project.id).dig(:interruptions, :total)
    assert_equal 2, read("last_7_days").dig(:interruptions, :total)
  end

  test "a period starting before the workspace's first cost.reported says Not recorded before that event's time" do
    task = world.task(at: t("2027-03-01T00:00:00Z"))
    world.cost(at: t("2027-03-12T00:00:00Z"), task: task, tokens: 10, spend: 0)

    assert_equal "2027-03-12T00:00:00.000000Z", read("last_30_days").dig(:spend, :not_recorded_before)
    assert_equal "2027-03-12T00:00:00.000000Z", read("last_7_days").dig(:spend, :not_recorded_before)
    assert_nil read("today").dig(:spend, :not_recorded_before)
    assert_nil read.dig(:spend, :not_recorded_before)
  end

  # --- one task over All time (FR-157, FR-158, FR-169) ---------------------------

  test "one task: step time by kind equals its Timing section, classes add up to its time to Done, Ideas apart" do
    builder = world.scenario.seat(role: "builder", name: "Builder")
    reviewer = world.scenario.seat(role: "reviewer", name: "Reviewer")
    start = t("2027-03-01T00:00:00Z")
    at = ->(hours) { start + (hours * HOUR) }
    task = world.task(at: start, state: "done", ideas: true)
    criterion = world.criterion(task)
    hold = world.hold(task, reason: "owner_hold", at: at.call(1), closed: at.call(2))
    world.step(task, "idea", at.call(0), at.call(1))
    world.step(task, "wait_owner", at.call(1), at.call(2), subject: [ "hold", hold.id ])
    world.step(task, "idea", at.call(2), at.call(3))
    world.event("task.promoted", at: at.call(3), task: task)
    world.step(task, "wait_contract", at.call(3), at.call(4))
    world.step(task, "build", at.call(4), at.call(5), seat: builder, subject: [ "criterion", criterion.id ])
    world.step(task, "build", at.call(5), at.call(6), seat: builder)
    world.event("task.submitted", at: at.call(6), task: task, actor: builder)
    review = world.review_row(task, round: 0, reviewer: reviewer)
    world.step(task, "wait_review", at.call(6), at.call(7), subject: [ "review", review.id ])
    world.step(task, "review", at.call(7), at.call(8), seat: reviewer)
    world.event("review.passed", at: at.call(8), task: task, actor: reviewer, subject: [ "review", review.id ])
    world.event("task.done", at: at.call(8), task: task, actor: reviewer)

    answer = read
    time = answer.fetch(:time)
    assert_equal [ 5.0 * HOUR, 3.0 * HOUR ], time.values_at(:total_seconds, :ideas_seconds)
    assert_equal time.fetch(:total_seconds), time.fetch(:by_class).sum { |row| row.fetch(:seconds) }
    assert_equal({ "idea" => 7200.0, "wait_owner" => 3600.0 },
      time.fetch(:ideas_by_kind).to_h { |row| [ row.fetch(:step_kind), row.fetch(:seconds) ] })
    assert_equal [ 1, 5.0 * HOUR ], answer.dig(:throughput, :time_to_done).values_at(:count, :median_seconds)
    assert_equal [ 1, 3.0 * HOUR ], answer.dig(:throughput, :time_in_ideas).values_at(:count, :median_seconds)

    timeline = Leverage::Reads::TaskTimeline.call(world.workspace_id, task.id, as_of: AS_OF)
      .group_by { |step| step.fetch(:kind) }.transform_values { |steps| steps.sum { |step| step.fetch(:seconds) } }
    assert_equal timeline, AnalyticsWorld.lifetime_by_kind(world.workspace_id, as_of: AS_OF).fetch(task.id)
    # The drill-down from a kind's row lists the part after Time in Ideas,
    # as the row does: wait_owner's hour in Ideas is not in its list.
    time.fetch(:by_kind).each do |row|
      assert_equal row.fetch(:seconds),
        read(figure: "step_kind", value: row.fetch(:step_kind)).fetch(:tasks).sum { |entry| entry.fetch(:seconds) }
    end
    assert_empty read(figure: "step_kind", value: "idea").fetch(:tasks)
    assert_equal Leverage::Reads::TaskTimeline.lifetime_seconds(Leverage::Reads::TaskTimeline.call(world.workspace_id, task.id)),
      time.fetch(:total_seconds) + time.fetch(:ideas_seconds)

    criteria = answer.fetch(:criteria)
    assert_equal [ 3600.0, 3600.0, 3600.0, 3600.0 ],
      criteria.values_at(:on_criterion_seconds, :unattributed_seconds, :wait_review_seconds, :review_seconds)
    assert_equal [ criterion.id, "A made-up criterion", 3600.0 ],
      criteria.fetch(:top_criteria).sole.values_at(:criterion_id, :text, :seconds)
    reviews = answer.fetch(:reviews)
    assert_equal [ { round: 1, tasks: 1 } ], reviews.fetch(:done_rounds)
    assert_equal({ tasks: 1, of: 1, share: 1.0 }, reviews.fetch(:done_at_first_review))
    agents = answer.dig(:agents, :seats).to_h { |row| [ row.dig(:seat, :name), row ] }
    assert_equal [ 7200.0, 1, 1.0, 0.5 ], agents.fetch("Builder").values_at(:working_seconds, :built_done, :first_review_share, :on_criterion_share)
    assert_equal [ 3600.0, 1 ], agents.fetch("Reviewer").values_at(:working_seconds, :reviews_ended)
    assert_equal [ task.id ], read(figure: "done_at_first_review").fetch(:tasks).map { |row| row.dig(:task, :task_id) }
    assert_equal [ 5.0 * HOUR ], read(figure: "done_in_rounds", value: "1").fetch(:tasks).map { |row| row.fetch(:seconds) }
  end

  # --- attribution (FR-160, FR-161, FR-163, FR-164) -------------------------------

  test "a failed review counts under its rule when a check failed it, else under criteria, and on that round's builder" do
    first = world.scenario.seat(role: "builder", name: "First builder")
    second = world.scenario.seat(role: "builder", name: "Second builder")
    reviewer = world.scenario.seat(role: "reviewer", name: "Reviewer")
    rule = world.scenario.rule(name: "Done gate")
    task = world.task(at: t("2027-03-12T00:00:00Z"), state: "working")
    check = world.check(task, rule: rule, hook: "task.before_done", result: "failed",
      attempts: [ [ t("2027-03-12T02:00:00Z"), t("2027-03-12T02:00:01Z"), t("2027-03-12T02:00:02Z") ] ])
    world.event("task.submitted", at: t("2027-03-12T01:00:00Z"), task: task, actor: first)
    review0 = world.review_row(task, round: 0, reviewer: reviewer, failed_rule_check: check)
    world.event("review.failed", at: t("2027-03-12T02:00:02Z"), task: task, actor: reviewer, subject: [ "review", review0.id ],
      payload: { failed_criterion_ids: [], failed_rule_check_id: check.id, lease_seat_id: first.id, wait_cause: nil })
    world.event("task.submitted", at: t("2027-03-12T03:00:00Z"), task: task, actor: second, round: 1)
    review1 = world.review_row(task, round: 1, reviewer: reviewer)
    world.event("review.failed", at: t("2027-03-12T04:00:00Z"), task: task, actor: reviewer, round: 1,
      subject: [ "review", review1.id ], payload: { failed_criterion_ids: [ SecureRandom.uuid ], failed_rule_check_id: nil,
                                                     lease_seat_id: second.id, wait_cause: nil })

    reviews = read("last_7_days").fetch(:reviews)
    assert_equal [ 0, 2, 1 ], reviews.values_at(:passed, :failed, :failed_under_criteria)
    assert_equal [ [ rule.id, 1 ] ], reviews.fetch(:failed_by_rule).map { |row| [ row.dig(:rule, :rule_id), row.fetch(:count) ] }
    assert_equal({ "First builder" => 1, "Second builder" => 1 },
      reviews.fetch(:failed_by_builder).to_h { |row| [ row.dig(:seat, :name), row.fetch(:count) ] })
    assert_equal [ [ "Reviewer", 0, 2 ] ], reviews.fetch(:by_reviewer).map { |row| [ row.dig(:seat, :name), row[:passed], row[:failed] ] }
    assert_equal 1, read("last_7_days", figure: "failed_reviews", value: rule.id).fetch(:total)
    assert_equal 1, read("last_7_days", figure: "failed_reviews", value: "criteria").fetch(:total)
  end

  test "spend counts on the credential recorded for its work, the one a credential.switched hands it to, and the agents that connect on their own" do
    first = world.scenario.credential(name: "Login one")
    second = world.scenario.credential(name: "Token two", kind: "api_token", provider: "openai_api")
    builder = world.scenario.seat(role: "builder", credential: first)
    own = world.scenario.seat(role: "builder", name: "Connects on its own")
    gone = SecureRandom.uuid
    claimed = ->(task, seat, credential, at) do
      world.event("task.claimed", at: t(at), task: task, actor: seat, payload: { seat_id: seat.id, credential_id: credential, model: nil })
    end
    task = world.task(at: t("2027-03-12T00:00:00Z"), state: "working")
    claimed.call(task, builder, first.id, "2027-03-12T01:00:00Z")
    world.cost(at: t("2027-03-12T02:00:00Z"), task: task, actor: builder, tokens: 100, spend: 0)
    world.event("credential.switched", at: t("2027-03-12T03:00:00Z"), task: task, actor: :app, subject: [ "credential", second.id ],
      payload: { from_credential_id: first.id, model: nil, seat_id: builder.id, review_id: nil, job_id: nil })
    world.cost(at: t("2027-03-12T04:00:00Z"), task: task, actor: builder, tokens: 200, spend: 1.5)
    other = world.task(at: t("2027-03-12T00:00:00Z"), state: "working")
    claimed.call(other, own, nil, "2027-03-12T01:00:00Z")
    world.cost(at: t("2027-03-12T02:00:00Z"), task: other, actor: own, tokens: 40, spend: 0)
    third = world.task(at: t("2027-03-12T00:00:00Z"), state: "working")
    claimed.call(third, builder, gone, "2027-03-12T01:00:00Z")
    world.cost(at: t("2027-03-12T02:00:00Z"), task: third, actor: builder, tokens: 7, spend: 0.5)

    spend = read("last_7_days").fetch(:spend)
    by = spend.fetch(:by_credential).to_h { |row| [ row.dig(:credential, :source) + ":" + row.dig(:credential, :name).to_s, row.values_at(:tokens, :spend) ] }
    assert_equal({ "credential:Login one" => [ 100, 0.0 ], "credential:Token two" => [ 200, 1.5 ],
                   "self_connected:" => [ 40, 0.0 ], "removed_credential:" => [ 7, 0.5 ] }, by)
    assert_equal [ 347, 2.0 ], spend.values_at(:tokens, :spend)
    assert_equal [ { work: "building", tokens: 347, spend: 2.0 } ], spend.fetch(:by_work)
    handoff = read("last_7_days").dig(:interruptions, :handoffs).sole
    assert_equal [ first.id, second.id, 1 ], [ handoff.dig(:from, :credential_id), handoff.dig(:to, :credential_id), handoff.fetch(:count) ]
  end

  test "every subject cost.reported can carry maps to a work the contract lists" do
    subjects = Leverage::Contract.registry.fetch("event_types").find { |type| type.fetch("type") == "cost.reported" }
      .fetch("subject_kinds")
    mapping = A::Spend::WORK_OF_SUBJECT
    missing = subjects - mapping.keys
    assert_empty missing, "cost.reported carries subject kinds Spend does not map to a work: #{missing.inspect}"
    works = Leverage::Contract.openapi.dig("components", "schemas", "AnalyticsWorkSpend", "properties", "work", "enum")
    job_kinds = Leverage::Contract.registry.fetch("job_kinds").map { |kind| kind.fetch("kind") }
    mapping.each_value do |work|
      Array(work == :job ? job_kinds : work).each { |each| assert_includes works, each }
    end
  end

  test "a reply in chat counts as replying, on the credential a switch names for its attempt, else on the agents that connect on their own" do
    token = world.scenario.credential(name: "Token one", kind: "api_token", provider: "openai_api")
    seat = world.scenario.seat(role: "builder", name: "Replier")
    first = SecureRandom.uuid
    second = SecureRandom.uuid
    world.cost(at: t("2027-03-12T01:00:00Z"), actor: seat, subject: [ "mention_attempt", first ], tokens: 30, spend: 0, project_id: nil)
    world.event("credential.switched", at: t("2027-03-12T02:00:00Z"), actor: :app, subject: [ "credential", token.id ],
      payload: { from_credential_id: nil, model: nil, seat_id: seat.id, review_id: nil, job_id: nil, mention_attempt_id: second },
      project_id: nil)
    world.cost(at: t("2027-03-12T03:00:00Z"), actor: seat, subject: [ "mention_attempt", second ], tokens: 70, spend: 0.25, project_id: nil)

    spend = read("last_7_days").fetch(:spend)
    assert_equal [ { work: "replying", tokens: 100, spend: 0.25 } ], spend.fetch(:by_work)
    by = spend.fetch(:by_credential).to_h { |row| [ row.dig(:credential, :source) + ":" + row.dig(:credential, :name).to_s, row.values_at(:tokens, :spend) ] }
    assert_equal({ "self_connected:" => [ 30, 0.0 ], "credential:Token one" => [ 70, 0.25 ] }, by)
    assert_empty spend.fetch(:top_tasks)
  end

  test "reply spend follows the credential captured for each attempt even after another account takes over" do
    old_account = world.scenario.credential(name: "Old mention account")
    current = world.scenario.credential(name: "Current mention account")
    replier = world.scenario.seat(role: "builder", credential: current)
    prompt = world.scenario.seat(role: "builder")
    original, fresh, without_account = Array.new(3) { SecureRandom.uuid }
    root = SecureRandom.uuid
    world.event("mention.started", at: t("2027-03-12T01:00:00Z"), actor: replier, subject: [ "mention", root ],
      payload: { attempt_id: original, credential_id: old_account.id }, project_id: nil)
    world.event("mention.started", at: t("2027-03-12T02:00:00Z"), actor: replier, subject: [ "mention", root ],
      payload: { attempt_id: fresh, credential_id: current.id }, project_id: nil)
    world.event("mention.started", at: t("2027-03-12T02:01:00Z"), actor: prompt, subject: [ "mention", SecureRandom.uuid ],
      payload: { attempt_id: without_account, credential_id: nil }, project_id: nil)
    world.cost(at: t("2027-03-12T03:00:00Z"), actor: replier, subject: [ "mention_attempt", original ], tokens: 30, spend: 0.25, project_id: nil)
    world.cost(at: t("2027-03-12T03:01:00Z"), actor: replier, subject: [ "mention_attempt", fresh ], tokens: 70, spend: 0.5, project_id: nil)
    world.cost(at: t("2027-03-12T03:02:00Z"), actor: prompt, subject: [ "mention_attempt", without_account ], tokens: 10, spend: 0, project_id: nil)
    old_account.destroy!

    spend = read("last_7_days").fetch(:spend)
    assert_equal [ { work: "replying", tokens: 110, spend: 0.75 } ], spend.fetch(:by_work)
    by = spend.fetch(:by_credential).to_h { |row| [ row.dig(:credential, :source), row.values_at(:tokens, :spend) ] }
    assert_equal({ "removed_credential" => [ 30, 0.25 ], "credential" => [ 70, 0.5 ], "self_connected" => [ 10, 0.0 ] }, by)
  end

  test "a job's spend counts on its project and on no task, and a job's interruption is counted apart with no recovery time" do
    login = world.scenario.credential(name: "Orchestrator login")
    orchestrator = world.scenario.orchestrator(credential: login)
    project = world.scenario.project(name: "Website")
    task = world.task(at: t("2027-03-12T00:00:00Z"), project: project, state: "working")
    job = world.job(kind: "rule_check", task: task, at: t("2027-03-12T01:00:00Z"))
    world.event("job.claimed", at: t("2027-03-12T01:00:00Z"), task: task, actor: orchestrator, subject: [ "job", job.id ],
      payload: { credential_id: login.id, model: nil })
    world.cost(at: t("2027-03-12T01:30:00Z"), task: task, actor: orchestrator, subject: [ "job", job.id ], tokens: 50, spend: 0.2)
    world.event("credential.limit_reached", at: t("2027-03-12T01:40:00Z"), task: task, actor: :app, subject: [ "credential", login.id ],
      payload: { seat_id: orchestrator.id, review_id: nil, job_id: job.id, window: "weekly", reset_at: nil })

    answer = read("last_7_days")
    spend = answer.fetch(:spend)
    assert_equal [ [ project.id, 50, 0.2 ] ], spend.fetch(:by_project).map { |row| [ row.dig(:project, :project_id), row[:tokens], row[:spend] ] }
    assert_empty spend.fetch(:top_tasks)
    assert_equal [ [ "rule_check", 50 ] ], spend.fetch(:by_work).map { |row| row.values_at(:work, :tokens) }
    assert_equal "Orchestrator login", spend.fetch(:by_credential).sole.dig(:credential, :name)
    interruptions = answer.fetch(:interruptions)
    assert_equal [ 1, [ { window: "weekly", count: 1 } ] ], interruptions.values_at(:total, :by_window)
    assert_equal [ [ login.id, "rule_check", 1 ] ],
      interruptions.fetch(:jobs).map { |row| [ row.dig(:credential, :credential_id), row[:job_kind], row[:count] ] }
    assert_equal 0, interruptions.dig(:recovery, :durations, :count)
    assert_equal 0, interruptions.dig(:recovery, :still_open)
  end

  test "a task moved between projects: its steps under its current project, its spend under each report's project" do
    old = world.scenario.project(name: "Old")
    new = world.scenario.project(name: "New")
    task = world.task(at: t("2027-03-12T00:00:00Z"), project: new)
    world.step(task, "wait_contract", t("2027-03-12T00:00:00Z"), t("2027-03-12T01:00:00Z"))
    world.cost(at: t("2027-03-12T00:30:00Z"), task: task, project_id: old.id, tokens: 9, spend: 0.9)

    in_old = read("last_7_days", project_id: old.id)
    in_new = read("last_7_days", project_id: new.id)
    assert_equal [ 0.0, 9 ], [ in_old.dig(:time, :total_seconds), in_old.dig(:spend, :tokens) ]
    assert_equal [ 3600.0, 0 ], [ in_new.dig(:time, :total_seconds), in_new.dig(:spend, :tokens) ]
    assert_equal 0, read("last_7_days", project_id: :none).dig(:spend, :tokens)
    assert_equal "one", in_old.dig(:meta, :project_scope)
  end

  test "a Needs you item about the workspace counts under All projects only, one about a task under its project" do
    project = world.scenario.project
    task = world.task(at: t("2027-03-12T00:00:00Z"), project: project)
    world.inbox(kind: "orchestrator_offline", about: [ "workspace", nil ], at: t("2027-03-12T00:00:00Z"))
    world.inbox(kind: "past_round_limit", about: [ "task", task.id ], at: t("2027-03-12T00:00:00Z"),
      resolved: t("2027-03-12T00:20:00Z"))

    kinds = ->(answer) { answer.dig(:waiting, :needs_you).to_h { |row| [ row.fetch(:kind), row.values_at(:opened, :still_open) ] } }
    assert_equal({ "orchestrator_offline" => [ 1, 1 ], "past_round_limit" => [ 1, 0 ] }, kinds.call(read("last_7_days")))
    assert_equal({ "past_round_limit" => [ 1, 0 ] }, kinds.call(read("last_7_days", project_id: project.id)))
    assert_equal({}, kinds.call(read("last_7_days", project_id: :none)))
    resolved = read("last_7_days").dig(:waiting, :needs_you).find { |row| row.fetch(:kind) == "past_round_limit" }.fetch(:resolved)
    assert_equal 1200.0, resolved.fetch(:median_seconds)
  end

  test "throughput counts who added each task, and the drill-down lists the same tasks as the count" do
    agent = world.scenario.seat(role: "builder")
    world.task(at: t("2027-03-12T00:00:00Z"))
    world.task(at: t("2027-03-12T00:00:00Z"), gallery: "made-up-entry")
    by_agent = world.task(at: t("2027-03-12T00:00:00Z"), actor: agent)

    added = read("last_7_days").dig(:throughput, :added)
    assert_equal({ total: 3, by_owner: 1, from_gallery: 1, by_agent: 1 }, added)
    assert_equal 3, read("last_7_days", figure: "added").fetch(:total)
    assert_equal [ by_agent.id ], read("last_7_days", figure: "added", value: "agent").fetch(:tasks).map { |row| row.dig(:task, :task_id) }
  end

  test "a removed rule and a removed seat with figures in the period are listed, marked removed" do
    rule = world.scenario.rule(name: "Gone rule")
    seat = world.scenario.seat(role: "builder", name: "Gone seat")
    task = world.task(at: t("2027-03-12T00:00:00Z"), state: "working")
    world.check(task, rule: rule, attempts: [ [ t("2027-03-12T00:00:00Z"), t("2027-03-12T00:00:01Z"), t("2027-03-12T00:00:02Z") ] ])
    world.step(task, "build", t("2027-03-12T01:00:00Z"), t("2027-03-12T02:00:00Z"), seat: seat)
    rule.update_columns(removed_at: t("2027-03-13T00:00:00Z"))
    seat.update_columns(removed_at: t("2027-03-13T00:00:00Z"))

    answer = read("last_7_days")
    assert_equal [ "Gone rule", true ], answer.dig(:rule_checks, :rules).sole.fetch(:rule).values_at(:name, :removed)
    assert_equal [ "Gone seat", true, 3600.0 ],
      answer.dig(:agents, :seats).sole.then { |row| [ row.dig(:seat, :name), row.dig(:seat, :removed), row[:working_seconds] ] }
  end

  # --- privacy and deletion (FR-168) -----------------------------------------------

  test "a task whose content was deleted keeps its figures and shows no title" do
    task = world.task(at: t("2027-03-12T00:00:00Z"), title: "A secret plan", content_deleted: true)
    builder = world.scenario.seat(role: "builder")
    world.cost(at: t("2027-03-12T01:00:00Z"), task: task, actor: builder, tokens: 5, spend: 0.1)

    top = read("last_7_days").dig(:spend, :top_tasks).sole
    assert_equal [ task.id, nil, true, 5 ], [ top.dig(:task, :task_id), top.dig(:task, :title), top.dig(:task, :content_deleted), top[:tokens] ]
  end

  test "the answer holds no secret, prompt, reviewer note, payload, details or account email" do
    login = world.scenario.credential(name: "Login", account_email: "someone@example.com")
    builder = world.scenario.seat(role: "builder", credential: login)
    reviewer = world.scenario.seat(role: "reviewer")
    task = world.task(at: t("2027-03-12T00:00:00Z"), title: "Visible title", state: "working")
    task.update_columns(details: "Private task details")
    world.event("task.claimed", at: t("2027-03-12T00:10:00Z"), task: task, actor: builder,
      payload: { seat_id: builder.id, credential_id: login.id, model: "made-up-model" })
    review = world.review_row(task, round: 0, reviewer: reviewer)
    world.event("review.failed", at: t("2027-03-12T01:00:00Z"), task: task, actor: reviewer, subject: [ "review", review.id ],
      payload: { failed_criterion_ids: [], failed_rule_check_id: nil, lease_seat_id: builder.id, wait_cause: "credential_limit" })
    world.cost(at: t("2027-03-12T01:00:00Z"), task: task, actor: builder, tokens: 5, spend: 0.1)

    text = JSON.generate([ read("last_7_days"), *A::FIGURES.keys.map do |figure|
      takes, values = A::FIGURES.fetch(figure)
      value = takes == :required ? (values == :round ? "1" : "build") : nil
      read("last_7_days", figure: figure, value: value)
    end ])
    [ "someone@example.com", "Made-up reviewer notes", "Private task details", world.owner.email_address,
      "made-up-model", "\"payload\"", "lease_seat_id", "wait_cause" ].compact.each do |forbidden|
      refute_includes text, forbidden
    end
    assert_includes text, "Visible title"
  end

  test "the read writes no event and changes no state" do
    task = world.task(at: t("2027-03-12T00:00:00Z"))
    world.step(task, "wait_contract", t("2027-03-12T00:00:00Z"), nil)
    before = [ Event.count, TaskStep.count, Command.count, Workspace.find(world.workspace_id).last_seq ]

    read
    read("today", figure: "work_in_progress")

    assert_equal before, [ Event.count, TaskStep.count, Command.count, Workspace.find(world.workspace_id).last_seq ]
  end

  # The tasks behind rounds_exceeded need only the holds and the tasks
  # under the filter, as the count does, not the Time in Ideas pass over
  # every task.created that the filtered-task CTE makes.
  test "the rounds_exceeded drill-down reads no task.created" do
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
    read(figure: "rounds_exceeded")
    ActiveSupport::Notifications.unsubscribe(subscriber)

    assert_empty statements.grep(/task\.created/)
  end
end
