require "test_helper"
require_relative "entries/jobs_support"

class TaskTagsTest < ActiveSupport::TestCase
  include JobsSupport

  setup do
    use_scenario
    @task = scenario.task(state: "ready")
    @target = scenario.task(state: "backlog")
  end

  def add(task, kind: "blocked", **definition)
    owner_command("add_tag", { "id" => task.id, "kind" => kind }.merge(definition.stringify_keys))
  end

  def tag(outcome)
    TaskTag.find(assert_completed(outcome).result.fetch("tag_id"))
  end

  test "self and indirect Blocked cycles are refused, including a Warning changed to Blocked" do
    assert_refused("dependency_cycle", add(@task, target_task_id: @task.id))
    third = scenario.task
    tag(add(@task, target_task_id: @target.id))
    tag(add(@target, target_task_id: third.id))
    assert_refused("dependency_cycle", add(third, target_task_id: @task.id))
    warning = tag(add(third, kind: "warning", target_task_id: @task.id))
    assert_empty events_written {
      assert_refused("dependency_cycle", owner_command("change_tag",
        { "id" => third.id, "tid" => warning.id, "revision" => 1, "kind" => "blocked" }))
    }
    assert_equal [ "warning", 1 ], warning.reload.values_at(:kind, :revision)
  end

  test "a Cancelled source keeps its tag as history and cannot close a dependency cycle" do
    history = tag(add(@task, target_task_id: @target.id))
    assert_completed owner_command("cancel", { "id" => @task.id })
    reverse = tag(add(@target, target_task_id: @task.id))

    assert_equal [ @task.id, @target.id, "blocked", "open", 1, nil ], history.reload.values_at(:task_id, :target_task_id, :kind, :state, :revision, :removed_at)
    assert_equal [ @target.id, @task.id, "blocked", "open" ], reverse.values_at(:task_id, :target_task_id, :kind, :state)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "a live source with the same edge still refuses the reverse Blocked tag" do
    original = tag(add(@task, target_task_id: @target.id))
    assert_empty events_written { assert_refused "dependency_cycle", add(@target, target_task_id: @task.id) }
    assert_equal [ original.id ], TaskTag.where(workspace_id: scenario.workspace_id).pluck(:id)
  end

  test "a refused batch creates neither a task nor tags even when only its last entry is bad" do
    named = { "kind" => "warning", "target_task_id" => @target.id }
    other = Scenario.new.task
    base = { "title" => "A tagged task" }
    [
      [ named, named.merge("kind" => "blocked") ],
      [ named, named.merge("target_task_id" => other.id) ],
      Array.new(21) { |index| { "kind" => "blocked", "statement" => "Waiting for #{index}" } }
    ].each do |tags|
      assert_no_difference [ "Task.count", "TaskTag.count" ] do
        assert_empty events_written { assert_refused("invalid_state", owner_command("add_task", base.merge("tags" => tags))) }
      end
    end
  end

  test "tags do not cause a step, hold or Needs you item and retain their original identity across edits" do
    assert_no_difference [ "TaskStep.count", "Hold.count", "InboxItem.count" ] do
      row = tag(add(@task, statement: "Waiting for signed proof"))
      key = new_key
      change = { "id" => @task.id, "tid" => row.id, "kind" => "warning", "revision" => 1 }
      assert_completed(owner_command("change_tag", change, key: key))
      assert_completed(owner_command("change_tag", change, key: key))
      assert_refused("invalid_state", owner_command("change_tag", change))
      assert_equal [ "warning", "open", 2, "owner", nil ], row.reload.values_at(:kind, :state, :revision, :added_by_kind, :added_by_seat_id)
      assert_completed(owner_command("remove_tag", change.slice("id", "tid").merge("revision" => 2)))
      assert_predicate row.reload.removed_at, :present?
      assert_equal %w[task.tag_added task.tag_changed task.tag_removed], Event.where(subject_id: row.id).order(:seq).pluck(:type)
    end
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "new Blocked tags on Done targets are already resolved, and cancellation leaves the tag open" do
    done = scenario.task(state: "done")
    closed = tag(add(@task, target_task_id: done.id))
    assert_equal [ "resolved", "named_task_done" ], closed.values_at(:state, :resolution_source)
    assert_equal Event.find_by!(task_id: done.id, type: "task.done").id, closed.resolution_event_id
    unresolved = tag(add(@task, target_task_id: @target.id))
    assert_completed(owner_command("cancel", { "id" => @target.id }))
    assert_equal [ "open", 1 ], unresolved.reload.values_at(:state, :revision)
  end

  test "a builder resolves its own open Blocked tag with evidence or downgrades it with a nonempty reason" do
    builder = own_seat
    task = scenario.task(state: "working", builder: builder)
    other = own_seat
    before = scenario.workspace.reload.last_seq
    blocked = tag(add(task, statement: "An account is needed"))
    evidence = { "kind" => "note", "value" => "The test report in the work folder." }
    body = { "id" => task.id, "tid" => blocked.id, "revision" => 1, "evidence" => evidence }
    assert_refused("not_holder", seat_command(other, "resolve_tag", body))
    key = new_key
    assert_completed(seat_command(builder, "resolve_tag", body, key: key))
    assert_completed(seat_command(builder, "resolve_tag", body, key: key))
    assert_refused("invalid_state", seat_command(builder, "resolve_tag", body))
    assert_equal [ "holder", evidence, 2 ], blocked.reload.values_at(:resolution_source, :resolution_evidence, :revision)
    second = tag(add(task, statement: "New account needed"))
    change = body.except("evidence").merge("tid" => second.id, "reason" => "An existing account works.")
    assert_completed(seat_command(builder, "downgrade_tag", change))
    assert_equal [ "warning", 2, change["reason"] ], second.reload.values_at(:kind, :revision, :downgrade_reason)
    assert_refused("invalid_state", seat_command(builder, "downgrade_tag", change))
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end
end
