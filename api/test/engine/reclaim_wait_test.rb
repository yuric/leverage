require "test_helper"
require_relative "entries/jobs_support"

class ReclaimWaitTest < ActiveSupport::TestCase
  include JobsSupport

  setup do
    use_scenario
    @builder = scenario.seat(role: "builder", credential: scenario.credential)
    @rule = scenario.with_shipped_rules(off: Leverage::Rules::Shipped.all.map(&:key)).find { |rule| rule.key == "reclaim_wait" }
  end

  test "one item opens after thirty minutes, lists the former builder and resolves on the next claim" do
    enable_rule
    task, expiry = reclaim

    sweep(expiry.effective_at + 1799)
    assert_empty items
    sweep(expiry.effective_at + 1800)
    assert_equal 1, items.count
    opened = event("inbox.opened", task)
    check = event("check.finished", task)
    assert_equal [ "app", nil, expiry.id ], [ opened.actor_kind, opened.command_id, opened.cause_id ]
    assert_equal expiry.effective_at + 1800, opened.effective_at
    assert_equal [ "task.reclaim_wait", "applied", "reclaimed_task_waiting", expiry.id ],
      check.payload.values_at("hook", "result", "effect", "subject_id")
    assert_equal %w[open_task open_agents other], items.sole.choices
    assert_equal({ "seat_id" => @builder.id, "waited_minutes" => 30 }, items.sole.facts)

    sweep(expiry.effective_at + 2400)
    assert_equal 1, items.count
    with_time(expiry.effective_at + 2400) do
      reading = Leverage::Reads::Inbox.call(scenario.workspace_id).fetch(:items).sole
      assert_equal({ "seat_id" => @builder.id, "waited_minutes" => 40 }, reading.fetch(:facts))
      assert_completed(seat_command(@builder, "claim"))
    end
    assert_equal "resolved", items.sole.state
    assert_equal event("task.claimed", task).id, event("inbox.resolved", task).cause_id
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
  end

  test "a pending claim closes the reminder as its requester when the owner disables the last gate" do
    enable_rule
    task, expiry = reclaim
    sweep(expiry.effective_at + 1800)
    gate = model_rule(hook: "task.before_claim")
    with_time(expiry.effective_at + 1900) do
      assert_equal :pending, seat_command(@builder, "claim").outcome
      assert_completed(owner_command("disable_rule", { "id" => gate.id }))
    end
    assert_equal "working", task.reload.state
    claimed = event("task.claimed", task)
    closed = event("inbox.resolved", task)
    assert_equal [ claimed.actor_kind, @builder.id, claimed.command_id, claimed.id ],
      [ closed.actor_kind, closed.actor_id, closed.command_id, closed.cause_id ]
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
  end

  test "while the rule is off, a reclaimed task never opens an item" do
    _task, expiry = reclaim
    sweep(expiry.effective_at + 3600)
    assert_empty items
  end

  test "a late reminder follows the latest task event even if it became due earlier" do
    task, expiry = reclaim
    with_time(expiry.effective_at + 2400) do
      assert_completed(owner_command("add_comment", { "id" => task.id, "text" => "Checking progress." }))
      enable_rule
    end
    sweep(expiry.effective_at + 2500)
    assert_equal event("comment.added", task).effective_at, event("inbox.opened", task).effective_at
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
  end

  test "ordinary releases never open an item" do
    enable_rule
    task = working_task
    assert_completed(seat_command(@builder, "release", { "id" => task.id, "reason" => "unable_to_continue" }))

    sweep(scenario.database_now + 3600)
    assert_empty items
  end

  test "a task that leaves Ready before the deadline does not open an item when it returns" do
    enable_rule
    returned, expiry = reclaim
    assert_completed(owner_command("edit_contract", contract_body.merge("id" => returned.id)))
    assert_completed(owner_command("complete_contract", contract_body.merge("id" => returned.id)))

    sweep(expiry.effective_at + 3600)
    assert_empty items
  end

  %w[edit_contract cancel].each do |command|
    test "the item closes on #{command}" do
      enable_rule
      task, expiry = reclaim
      sweep(expiry.effective_at + 1800)
      assert_equal "open", items.find_by(about_id: task.id)&.state
      assert_completed(owner_command(command, contract_body.merge("id" => task.id)))
      assert_equal "resolved", items.find_by!(about_id: task.id).state
      assert_empty Leverage::Replay.diff(scenario.workspace_id)
      assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
    end
  end

  private

  def enable_rule
    assert_not_nil @rule, "the shipped reclaim wait rule"
    assert_completed(owner_command("enable_rule", { "id" => @rule.id }))
  end

  def working_task
    # This construction writes fixture events, so audit begins after it.
    task = scenario.task(state: "ready")
    @setup_seq = scenario.workspace.reload.last_seq
    assert_completed(seat_command(@builder, "claim"))
    task.reload
  end

  def reclaim
    task = working_task
    sweep(task.lease_due_at + 1)
    assert_equal "ready", task.reload.state
    [ task, event("task.lease_expired", task) ]
  end

  def event(type, task)
    Event.where(workspace_id: scenario.workspace_id, task_id: task.id, type: type).order(:seq).last!
  end

  def items
    InboxItem.where(workspace_id: scenario.workspace_id, kind: "reclaimed_task_waiting")
  end

  def sweep(at)
    with_time(at) { Leverage::Sweep.sweep_workspace(scenario.workspace_id) }
  end

  def with_time(at, &block)
    answering(Leverage::WorkspaceLock, :clock, -> { at }) do
      answering(Leverage::Sweep, :database_now, -> { at }, &block)
    end
  end
end
