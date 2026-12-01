require "test_helper"
require_relative "rows"

class DirectingDataTest < ActiveSupport::TestCase
  include DbRows

  test "FR-153: the database dates a state change without redating an edit" do
    task_id = task
    initial = state_changed_at(task_id)

    sql("UPDATE tasks SET title = 'A revised title', state = 'backlog' WHERE id = $1", task_id)
    assert_equal initial, state_changed_at(task_id)

    before_change = db.select_value("SELECT clock_timestamp()")
    sql("UPDATE tasks SET state = 'ready' WHERE id = $1", task_id)
    event(task_id: task_id, type: "task.ready")
    assert_operator state_changed_at(task_id), :>=, before_change
  end

  test "FR-126 and FR-136: chat stores an author and retains the message when its text is deleted" do
    agent_id = seat
    values = { workspace_id: workspace, text: "A made-up reply", created_at: Time.current }

    assert_rejected { insert("chat_messages", **values, author_kind: "seat") }
    assert_rejected { insert("chat_messages", **values, author_kind: "owner", author_seat_id: agent_id) }
    assert_rejected { insert("chat_messages", **values.merge(text: "  "), author_kind: "owner") }
    assert_rejected { insert("chat_messages", **values.merge(text: "x" * 4001), author_kind: "owner") }

    id = insert("chat_messages", **values, author_kind: "seat", author_seat_id: agent_id)
    assert_rejected { sql("UPDATE chat_messages SET text = NULL WHERE id = $1", id) }
    sql("UPDATE chat_messages SET text = NULL, deleted_at = clock_timestamp() WHERE id = $1", id)
    assert_equal [ [ id, agent_id, nil ] ],
      sql("SELECT id, author_seat_id, text FROM chat_messages WHERE id = $1", id).rows
  end

  test "FR-128 and FR-129: only one attempt can be open and reports survive an attempt ending" do
    message_id = insert("chat_messages", workspace_id: workspace, author_kind: "owner",
      text: "A made-up message", created_at: Time.current)
    mention_id = insert("mentions", workspace_id: workspace, author_kind: "owner",
      owner_chat_message_id: message_id, source_chat_message_id: message_id, seat_id: seat, opened_at: Time.current)
    now = Time.current
    values = { workspace_id: workspace, mention_id: mention_id, opened_at: now, ends_at: now + 10.minutes }
    attempt_id = insert("mention_attempts", **values)
    assert_rejected(ActiveRecord::RecordNotUnique) { insert("mention_attempts", **values) }
    assert_rejected { sql("UPDATE mention_attempts SET ending = 'interrupted' WHERE id = $1", attempt_id) }
    sql("UPDATE mention_attempts SET ending = 'interrupted', ended_at = $2 WHERE id = $1", attempt_id, now + 1.minute)
    sql(<<~SQL, attempt_id, now + 11.minutes)
      UPDATE mention_attempts SET tokens = 20, spend = 0.1, reported_at = $2 WHERE id = $1
    SQL
    assert_accepted { insert("mention_attempts", **values.merge(opened_at: now + 12.minutes, ends_at: now + 22.minutes)) }
    assert_equal [ [ "interrupted", 20, BigDecimal("0.1") ] ],
      sql("SELECT ending, tokens, spend FROM mention_attempts WHERE id = $1", attempt_id).rows
  end

  test "FR-138: two requests on one task keep independent holds and response read times" do
    task_id = task
    agent_id = seat
    at = db.select_value("SELECT clock_timestamp()")
    first_hold = access_hold(task_id, agent_id, at)
    second_hold = access_hold(task_id, agent_id, at)
    values = { workspace_id: workspace, task_id: task_id, asking_seat_id: agent_id, opened_at: at }
    assert_rejected { insert("access_requests", **values, hold_id: first_hold, solutions: [ { text: "Only one" } ]) }
    first_request = insert("access_requests", **values, hold_id: first_hold)
    second_request = insert("access_requests", **values, hold_id: second_hold)
    assert_rejected(ActiveRecord::RecordNotUnique) { insert("access_requests", **values, hold_id: first_hold) }

    first_response = access_response(first_request, at)
    later = at + 1.minute
    access_response(first_request, later)
    access_response(second_request, later)
    sql("UPDATE access_responses SET read_at = $2 WHERE id = $1", first_response, later)
    sql("UPDATE holds SET closed_at = $2 WHERE id = $1", first_hold, later)

    assert_equal [ [ later ], [ nil ] ], sql(<<~SQL, first_request).rows
      SELECT read_at FROM access_responses WHERE access_request_id = $1 ORDER BY created_at
    SQL
    assert_equal [ [ nil ] ], sql("SELECT closed_at FROM holds WHERE id = $1", second_hold).rows
  end

  test "FR-143 and FR-151: only active tags and labels constrain names and task membership" do
    task_id = task
    target_id = task
    values = { workspace_id: workspace, task_id: task_id, target_task_id: target_id, kind: "blocked", added_by_kind: "owner",
      added_at: Time.current }
    first = insert("task_tags", **values)
    assert_rejected(ActiveRecord::RecordNotUnique) { insert("task_tags", **values.merge(kind: "warning")) }
    assert_rejected { insert("task_tags", **values.merge(statement: "An extra statement")) }
    sql("UPDATE task_tags SET removed_at = clock_timestamp() WHERE id = $1", first)
    assert_accepted { insert("task_tags", **values) }

    label_id = insert("labels", workspace_id: workspace, name: "Release", colour: "blue")
    assert_rejected(ActiveRecord::RecordNotUnique) do
      insert("labels", workspace_id: workspace, name: "release", colour: "blue")
    end
    membership = { workspace_id: workspace, task_id: task_id, label_id: label_id }
    insert("task_labels", **membership)
    assert_rejected(ActiveRecord::RecordNotUnique) { insert("task_labels", **membership) }
  end

  private

  def access_hold(task_id, seat_id, at)
    insert("holds", workspace_id: workspace, task_id: task_id, reason: "access", opened_at: at,
      opened_by_kind: "seat", opened_by_id: seat_id)
  end

  def access_response(request_id, at)
    insert("access_responses", workspace_id: workspace, access_request_id: request_id, text: "A made-up response",
      settles: false, created_at: at)
  end

  def state_changed_at(task_id)
    sql("SELECT state_changed_at FROM tasks WHERE id = $1", task_id).rows.first.first
  end
end
