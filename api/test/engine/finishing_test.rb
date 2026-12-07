require "test_helper"

class FinishingTest < ActiveSupport::TestCase
  F = Leverage::Finishing

  setup do
    @scenario = Scenario.new
    @builder = @scenario.seat(role: "builder")
  end

  test "after command grants the oldest completing approval and leaves the next waiting" do
    first = waiting_task
    second = waiting_task
    ctx = @scenario.context
    F.after_command(ctx)
    assert_equal @builder.id, first.reload.holder_seat_id
    assert_nil second.reload.holder_seat_id
    event = ctx.events.find { |written| written.type == "action.lease_granted" }
    assert_equal @builder.id, event&.payload&.fetch("lease_seat_id")
    assert_equal first.id, event.task_id
  end

  test "a managed builder gets an action lease only once an account is available" do
    credential = @scenario.credential(provider: "claude")
    @builder.update!(credential_id: credential.id)
    credential.update!(limited_since: @scenario.database_now, limited_until: @scenario.database_now + 1.hour)
    task = waiting_task
    F.after_command(@scenario.context)
    assert_nil task.reload.holder_seat_id

    credential.update!(limited_until: @scenario.database_now - 1.second)
    F.after_command(@scenario.context)
    assert_equal @builder.id, task.reload.holder_seat_id
  end

  test "a holder qualifies only while enabled and unpaused" do
    task = @scenario.finishing_task(builder: @builder, actions: [ { kind: "send", state: "approved" } ])
    assert F.builder_holds_task?(task)
    @builder.update!(paused: true)
    refute F.builder_holds_task?(task)
    @builder.update!(paused: false, enabled: false)
    refute F.builder_holds_task?(task)
  end

  test "settle leaves a holder's lease alone and holds a task whose builder is disabled" do
    task = @scenario.finishing_task(builder: @builder, actions: [ { kind: "send", state: "approved" } ])
    due = task.lease_due_at
    ctx = @scenario.context
    F.settle(ctx, task, by: nil)
    assert_equal due, task.reload.lease_due_at
    assert_empty ctx.events

    task.update!(holder_seat_id: nil, lease_due_at: nil)
    @builder.update!(enabled: false)
    F.settle(ctx, task, by: nil)
    assert_equal [ "action_unconfirmed" ], Leverage::Holds.open_holds(task).map(&:reason)
  end

  test "a close carrying a lease replaces the holder's earlier lease" do
    task = @scenario.finishing_task(builder: @builder, actions: [ { kind: "send", state: "approved" } ])
    ctx = @scenario.context
    hold = F.lose_builder(ctx, task, cause: nil)
    Leverage::Holds.close(ctx, hold: hold, task: task, lease_seat_id: @builder.id) do |event|
      F.settle(ctx, task, by: event)
    end
    assert_equal @builder.id, task.reload.holder_seat_id
    assert_in_delta ctx.at + ctx.workspace.lease_length_seconds, task.lease_due_at, 0.000001
    assert_nil task.resume_pending_since
  end

  # after_command reads the waiting tasks' approvals, builders and what the
  # builders hold once for all of them (finding SP-2). It grants as it
  # did when it asked Eligibility.builder_free? of each task in turn: in
  # the order of the completing approval, a builder's first waiting task
  # only (its first grant makes it busy for the rest), and at most
  # GRANT_LIMIT. The cause of a grant is the builder's release in the
  # command (finishing_together_test.rb, "the action lease follows the
  # previous builder as soon as other work is released"), and a managed
  # builder needs an available account (above).
  test "after command grants free builders in approval order, one lease each, at most GRANT_LIMIT" do
    busy, paused, disabled, removed = Array.new(4) { @scenario.seat(role: "builder") }
    free = Array.new(F::GRANT_LIMIT) { @scenario.seat(role: "builder") }
    order = [ busy, @builder, paused, free[0], disabled, @builder, free[1], removed, free[2], free[3], free[4] ]
    tasks = order.map { |seat| waiting_task(seat) }
    @scenario.task(state: "working", builder: busy)
    paused.update!(paused: true)
    disabled.update!(enabled: false)
    @scenario.remove(removed)
    ctx = @scenario.context
    F.after_command(ctx)

    granted = tasks.select { |task| task.reload.holder_seat_id }
    assert_equal [ 1, 3, 6, 8, 9 ].map { |index| tasks[index].id }, granted.map(&:id)
    assert_equal granted.map(&:builder_seat_id), granted.map(&:holder_seat_id)
    assert_equal granted.map(&:id), ctx.events.select { |event| event.type == "action.lease_granted" }.map(&:task_id)
  end

  # Eligibility.builder_free?: a task or an open review naming the seat
  # makes it busy whatever its lease's due time, and a General seat also
  # while it runs a claimed job.
  test "after command passes over a General builder holding a lapsed lease, a review or a live job" do
    lapsed, reviewing, running = Array.new(3) { @scenario.seat(role: "general") }
    tasks = [ lapsed, reviewing, running ].map { |seat| waiting_task(seat) }
    now = @scenario.database_now
    @scenario.make_due(@scenario.task(state: "working", builder: lapsed), at: now - 60)
    @scenario.review(@scenario.task(state: "in_review", builder: @builder), reviewer: reviewing)
    @scenario.job(kind: "contract_draft", task: @scenario.task, state: "claimed", seat: running)
    free = waiting_task(@scenario.seat(role: "general"))
    F.after_command(@scenario.context)

    assert_equal [ nil, nil, nil ], tasks.map { |task| task.reload.holder_seat_id }
    assert_equal free.builder_seat_id, free.reload.holder_seat_id
  end

  private

  def waiting_task(builder = @builder)
    @scenario.finishing_task(builder: builder, holder: false, actions: [ { kind: "send", state: "approved" } ])
  end
end
