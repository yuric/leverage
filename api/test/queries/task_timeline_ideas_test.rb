require "test_helper"
require_relative "../support/analytics_world"

# The task page's split of each step at the end of the task's Time in Ideas
# (PRD Rules for steps, rule 7; FR-157): TaskTimeline's ideas_seconds, on
# hand-built logs, checked against the value worked out by hand and against
# Analytics' Time in Ideas and total for the same single task, so the page
# and the reports cannot disagree.
class TaskTimelineIdeasTest < ActiveSupport::TestCase
  include OpenapiAssertions

  T = Leverage::Reads::TaskTimeline
  AS_OF = AnalyticsWorld.t("2027-03-17T19:00:00Z")
  HOUR = 3600

  setup { @world = AnalyticsWorld.new }

  attr_reader :world

  # Hours before AS_OF, counted from a start `span` hours before it.
  def at(hours, span:) = AS_OF - ((span - hours) * HOUR)

  # [kind, seconds, ideas_seconds] of each step, read at AS_OF.
  def split(task) = T.call(world.workspace_id, task.id, as_of: AS_OF).map { |step| step.values_at(:kind, :seconds, :ideas_seconds) }

  # Analytics' [total_seconds, ideas_seconds] over All time, the workspace's only task.
  def analytics
    answer = Leverage::Reads::Analytics.call(world.workspace_id, period: "all_time", time_zone: "UTC", as_of: AS_OF)
    answer.fetch(:time).values_at(:total_seconds, :ideas_seconds)
  end

  def assert_agrees_with_analytics(task)
    steps = T.call(world.workspace_id, task.id, as_of: AS_OF)
    ideas = steps.sum { |step| step.fetch(:ideas_seconds) }
    assert_equal analytics, [ T.lifetime_seconds(steps) - ideas, ideas ]
  end

  test "Analytics' one-task timeline: the hold inside Ideas is Time in Ideas, the 5 hours after promotion are not" do
    span = 8
    task = world.task(at: at(0, span:), state: "done", ideas: true)
    hold = world.hold(task, reason: "owner_hold", at: at(1, span:), closed: at(2, span:))
    world.step(task, "idea", at(0, span:), at(1, span:))
    world.step(task, "wait_owner", at(1, span:), at(2, span:), subject: [ "hold", hold.id ])
    world.step(task, "idea", at(2, span:), at(3, span:))
    world.event("task.promoted", at: at(3, span:), task: task)
    world.step(task, "wait_contract", at(3, span:), at(4, span:))
    world.step(task, "build", at(4, span:), at(8, span:))

    assert_equal [ [ "idea", 3600.0, 3600.0 ], [ "wait_owner", 3600.0, 3600.0 ], [ "idea", 3600.0, 3600.0 ],
                   [ "wait_contract", 3600.0, 0.0 ], [ "build", 14_400.0, 0.0 ] ], split(task)
    assert_equal [ 5.0 * HOUR, 3.0 * HOUR ], analytics
    assert_agrees_with_analytics(task)
  end

  test "a hold open across the promotion is split at the promotion's time, the open part measured to as_of" do
    # Added to Ideas at 0, held at 1, promoted at 2 while still held, read at 4.
    span = 4
    task = world.task(at: at(0, span:), state: "blocked", ideas: true)
    hold = world.hold(task, reason: "owner_hold", at: at(1, span:))
    world.step(task, "idea", at(0, span:), at(1, span:))
    world.step(task, "wait_owner", at(1, span:), nil, subject: [ "hold", hold.id ])
    world.event("task.promoted", at: at(2, span:), task: task)

    assert_equal [ [ "idea", 3600.0, 3600.0 ], [ "wait_owner", 10_800.0, 3600.0 ] ], split(task)
    assert_equal [ 2.0 * HOUR, 2.0 * HOUR ], analytics
    assert_agrees_with_analytics(task)
  end

  test "an idea never promoted is all Time in Ideas, a hold included" do
    span = 2
    task = world.task(at: at(0, span:), state: "blocked", ideas: true)
    hold = world.hold(task, reason: "owner_hold", at: at(1, span:))
    world.step(task, "idea", at(0, span:), at(1, span:))
    world.step(task, "wait_owner", at(1, span:), nil, subject: [ "hold", hold.id ])

    assert_equal [ [ "idea", 3600.0, 3600.0 ], [ "wait_owner", 3600.0, 3600.0 ] ], split(task)
    assert_equal [ 0.0, 2.0 * HOUR ], analytics
    assert_agrees_with_analytics(task)
  end

  test "an idea from an older log, whose task.created says imaginarium, is Time in Ideas too" do
    span = 1
    task = Task.create!(id: SecureRandom.uuid, workspace_id: world.workspace_id, title: "A made-up task", state: "ideas")
    world.event("task.created", at: at(0, span:), task: task, actor: :owner,
      payload: { state: "imaginarium", added_action_ids: [], imaginarium_entry: nil, added_criterion_ids: [] })
    world.step(task, "idea", at(0, span:), nil)

    assert_equal [ [ "idea", 3600.0, 3600.0 ] ], split(task)
    assert_agrees_with_analytics(task)
  end

  test "a task added straight to Backlog has no Time in Ideas, its hold included" do
    span = 2
    task = world.task(at: at(0, span:), state: "blocked")
    hold = world.hold(task, reason: "owner_hold", at: at(1, span:))
    world.step(task, "wait_contract", at(0, span:), at(1, span:))
    world.step(task, "wait_owner", at(1, span:), nil, subject: [ "hold", hold.id ])

    assert_equal [ [ "wait_contract", 3600.0, 0.0 ], [ "wait_owner", 3600.0, 0.0 ] ], split(task)
    assert_equal [ 2.0 * HOUR, 0.0 ], analytics
    assert_agrees_with_analytics(task)
  end

  test "the task page carries each step's ideas_seconds in the contract's shape" do
    task = world.task(at: AS_OF - HOUR, state: "ideas", ideas: true)
    world.step(task, "idea", AS_OF - HOUR, AS_OF - 1800)
    world.step(task, "wait_owner", AS_OF - 1800, AS_OF)

    page = Leverage::Reads::TaskPage.call(world.workspace_id, task.id)
    assert_matches_component("TaskPage", page.deep_stringify_keys)
    assert_equal [ [ "idea", 1800.0 ], [ "wait_owner", 1800.0 ] ],
      page.fetch(:steps).map { |step| step.values_at(:kind, :ideas_seconds) }
  end
end
