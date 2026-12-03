require "test_helper"
require_relative "../support/analytics_world"

# Done at the first review (FR-161, FR-165) reads only the verdicts,
# returns for rework and failed task.before_done checks of the tasks Done
# in the period under the project filter, and gives the same answer as the
# statement it replaced, which read those rows for the whole workspace and
# kept the tasks Done afterwards. OLD_FIRST_REVIEW is that statement, word
# for word, kept here as the reference.
#
# The log is made so that a careless narrowing would differ: a failed
# review before the period of a task Done inside it (narrowing the
# verdicts by the period would call it Done at the first review), tasks of
# another project and of No project, a task reviewed twice, a task
# returned for rework after a passed review, a task whose task.before_done
# check failed, a task Done before the period, and a reviewed task never
# Done. Times are fixed against AS_OF, Wednesday 17 March 2027, 12:00 in
# Los Angeles (19:00 UTC), so Today starts at 07:00Z that day.
class AnalyticsFirstReviewTest < ActiveSupport::TestCase
  A = Leverage::Reads::Analytics
  ZONE = "America/Los_Angeles".freeze
  AS_OF = AnalyticsWorld.t("2027-03-17T19:00:00Z")

  OLD_FIRST_REVIEW = <<~SQL.freeze
    first_review AS (
      SELECT task_id FROM events
      WHERE workspace_id = :w AND type IN ('review.passed', 'review.failed', 'task.returned_for_rework')
      GROUP BY task_id HAVING bool_and(type = 'review.passed')
      EXCEPT
      SELECT task_id FROM rule_checks
      WHERE workspace_id = :w AND hook = 'task.before_done' AND result = 'failed' AND task_id IS NOT NULL
    )
  SQL

  setup { @world = AnalyticsWorld.new }

  attr_reader :world

  def t(text) = AnalyticsWorld.t(text)

  # One task through its reviews to Done. verdicts: [[type, at, round]];
  # each review.* names a review row of its round, and a task.submitted by
  # the builder comes just before it.
  def reviewed(name, project:, verdicts:, done_at:, builder:, reviewer:)
    task = world.task(at: t("2027-03-01T10:00:00Z"), project: project, title: name)
    verdicts.each do |type, at, round|
      world.event("task.submitted", at: at - 60, task: task, actor: builder, round: round)
      if type == "task.returned_for_rework"
        world.event(type, at: at, task: task, actor: :owner, round: round)
      else
        review = world.review_row(task, round: round, reviewer: reviewer)
        world.event(type, at: at, task: task, actor: reviewer, round: round, subject: [ "review", review.id ])
      end
    end
    last_round = verdicts.map(&:last).max || 0
    world.event("task.done", at: done_at, task: task, actor: reviewer, round: last_round) if done_at
    task
  end

  # The tasks Done at the first review, by the replaced statement, under
  # the same period and filter as the read.
  def old_first(period, project_id)
    query = A::Query.new(world.workspace_id, period: period, time_zone: ZONE, project_id: project_id, as_of_seq: nil,
      as_of: AS_OF)
    query.rows(<<~SQL).map { |row| row.fetch("task_id") }.sort
      WITH #{query.task_events_cte(%w[task.done], name: "dev")},
      done AS (SELECT DISTINCT ON (task_id) task_id, round, effective_at FROM dev ORDER BY task_id, seq DESC),
      #{OLD_FIRST_REVIEW}
      SELECT task_id FROM done WHERE task_id IN (SELECT task_id FROM first_review)
    SQL
  end

  # The task ids first_review holds, under the read's period and filter.
  def first_review_set(period, project_id)
    query = A::Query.new(world.workspace_id, period: period, time_zone: ZONE, project_id: project_id, as_of_seq: nil,
      as_of: AS_OF)
    query.rows("WITH #{A::Reviews.done_cte(query)} SELECT task_id FROM first_review").map { |row| row.fetch("task_id") }.sort
  end

  # The failed task.before_done checks are taken away from first_review
  # (EXCEPT), so reading them for every task or only for the Done ones
  # leaves the same rows, and no answer can tell the two apart. So the
  # statement's text is checked: each part names done.
  test "both parts of first_review read only the tasks in done" do
    events, checks = A::Reviews.first_review_cte.split("EXCEPT")
    assert_includes events, "task_id IN (SELECT task_id FROM done)"
    assert_includes checks, "task_id IN (SELECT task_id FROM done)"
  end

  def read(period, project_id, figure: nil)
    A.call(world.workspace_id, period: period, time_zone: ZONE, project_id: project_id, as_of: AS_OF, figure: figure)
  end

  test "Done at the first review reads only the period's Done tasks and answers as the whole-workspace statement did" do
    scenario = world.scenario
    site = scenario.project(name: "Website")
    docs = scenario.project(name: "Docs")
    builder = scenario.seat(role: "builder", name: "Builder")
    other_builder = scenario.seat(role: "builder", name: "Other builder")
    reviewer = scenario.seat(role: "reviewer", name: "Reviewer")
    today = ->(hour) { t("2027-03-17T%02d:00:00Z" % hour) }
    long_ago = t("2027-03-02T10:00:00Z")

    once = reviewed("Passed once", project: site, verdicts: [ [ "review.passed", today.call(8), 0 ] ],
      done_at: today.call(8), builder: builder, reviewer: reviewer)
    twice = reviewed("Reviewed twice", project: site,
      verdicts: [ [ "review.failed", today.call(9), 0 ], [ "review.passed", today.call(10), 1 ] ],
      done_at: today.call(10), builder: builder, reviewer: reviewer)
    failed_before = reviewed("Failed before the period", project: site,
      verdicts: [ [ "review.failed", long_ago, 0 ], [ "review.passed", today.call(11), 1 ] ],
      done_at: today.call(11), builder: other_builder, reviewer: reviewer)
    returned = reviewed("Returned for rework", project: site,
      verdicts: [ [ "review.passed", today.call(12), 0 ], [ "task.returned_for_rework", today.call(13), 0 ],
                  [ "review.passed", today.call(14), 1 ] ],
      done_at: today.call(14), builder: builder, reviewer: reviewer)
    check_failed = reviewed("Done check failed", project: site, verdicts: [ [ "review.passed", today.call(15), 0 ] ],
      done_at: today.call(15), builder: other_builder, reviewer: reviewer)
    world.check(check_failed, rule: scenario.rule(name: "Tests pass"), hook: "task.before_done", result: "failed",
      created: today.call(15) - 30)
    last_week = reviewed("Done last week", project: site, verdicts: [ [ "review.passed", t("2027-03-12T18:00:00Z"), 0 ] ],
      done_at: t("2027-03-12T18:00:00Z"), builder: builder, reviewer: reviewer)
    in_docs = reviewed("Other project", project: docs, verdicts: [ [ "review.passed", today.call(9), 0 ] ],
      done_at: today.call(9), builder: other_builder, reviewer: reviewer)
    no_project = reviewed("No project", project: nil,
      verdicts: [ [ "review.failed", today.call(8), 0 ], [ "review.passed", today.call(9), 1 ] ],
      done_at: today.call(9), builder: builder, reviewer: reviewer)
    reviewed("Never Done", project: site, verdicts: [ [ "review.passed", today.call(16), 0 ] ], done_at: nil,
      builder: builder, reviewer: reviewer)

    # By hand: Done at the first review are the tasks whose every verdict
    # passed, with no return for rework and no failed task.before_done
    # check, among those Done in the period under the filter.
    first = { [ "today", site.id ] => [ once ], [ "today", docs.id ] => [ in_docs ], [ "today", :none ] => [],
              [ "today", nil ] => [ once, in_docs ], [ "last_7_days", site.id ] => [ once, last_week ],
              [ "all_time", nil ] => [ once, last_week, in_docs ] }
    done = { [ "today", site.id ] => [ once, twice, failed_before, returned, check_failed ], [ "today", docs.id ] => [ in_docs ],
             [ "today", :none ] => [ no_project ],
             [ "today", nil ] => [ once, twice, failed_before, returned, check_failed, in_docs, no_project ],
             [ "last_7_days", site.id ] => [ once, twice, failed_before, returned, check_failed, last_week ],
             [ "all_time", nil ] => [ once, twice, failed_before, returned, check_failed, last_week, in_docs, no_project ] }

    first.each do |(period, project_id), tasks|
      label = "#{period} #{project_id.inspect}"
      expected = tasks.map(&:id).sort
      of = done.fetch([ period, project_id ]).size
      assert_equal expected, old_first(period, project_id), "the replaced statement, #{label}"
      # first_review itself holds only these tasks: the whole-workspace
      # statement also held "Never Done" and, under a filter, the other
      # projects' tasks, so reading every review again fails here.
      assert_equal expected, first_review_set(period, project_id), "first_review, #{label}"

      answer = read(period, project_id)
      assert_equal({ tasks: expected.size, of: of, share: A::Numbers.share(expected.size, of) },
        answer.dig(:reviews, :done_at_first_review), label)
      listed = read(period, project_id, figure: "done_at_first_review").fetch(:tasks).map { |row| row.dig(:task, :task_id) }
      assert_equal expected, listed.sort, "drill-down, #{label}"

      # By agent: each builder's tasks Done and its share at the first
      # review, the builder being the writer of the last task.submitted.
      agents = answer.dig(:agents, :seats).to_h { |row| [ row.dig(:seat, :name), row ] }
      [ builder, other_builder ].each do |seat|
        built = done.fetch([ period, project_id ]).select { |task| last_builder(task) == seat.id }
        firsts = built.count { |task| tasks.include?(task) }
        row = agents[seat.name] || { built_done: 0, first_review_share: nil }
        assert_equal [ built.size, A::Numbers.share(firsts, built.size) ],
          row.values_at(:built_done, :first_review_share), "#{seat.name}, #{label}"
      end
    end
  end

  def last_builder(task)
    Event.where(task_id: task.id, type: "task.submitted").order(:seq).last.actor_id
  end
end
