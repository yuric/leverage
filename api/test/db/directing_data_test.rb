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
    assert_equal [ [ false ] ], sql("SELECT run_ceiling_reached FROM mention_attempts WHERE id = $1", attempt_id).rows
    assert_rejected { sql("UPDATE mention_attempts SET run_ceiling_reached = true WHERE id = $1", attempt_id) }
    assert_rejected { sql("UPDATE mention_attempts SET ending = 'interrupted' WHERE id = $1", attempt_id) }
    sql("UPDATE mention_attempts SET ending = 'interrupted', ended_at = $2 WHERE id = $1", attempt_id, now + 1.minute)
    sql(<<~SQL, attempt_id, now + 11.minutes)
      UPDATE mention_attempts SET tokens = 20, spend = 0.1, reported_at = $2, run_ceiling_reached = true WHERE id = $1
    SQL
    assert_accepted { insert("mention_attempts", **values.merge(opened_at: now + 12.minutes, ends_at: now + 22.minutes)) }
    assert_equal [ [ "interrupted", 20, BigDecimal("0.1"), true ] ],
      sql("SELECT ending, tokens, spend, run_ceiling_reached FROM mention_attempts WHERE id = $1", attempt_id).rows
  end

  test "a closed mention attempt keeps its captured credential ID after the credential is removed" do
    at = Time.current
    account = credential
    recipient = seat
    message = insert("chat_messages", workspace_id: workspace, author_kind: "owner", text: "A made-up message", created_at: at)
    mention = insert("mentions", workspace_id: workspace, author_kind: "owner", owner_chat_message_id: message,
      source_chat_message_id: message, seat_id: recipient, opened_at: at)
    values = { workspace_id: workspace, mention_id: mention, opened_at: at, ends_at: at + 10.minutes }
    recorded = insert("mention_attempts", **values, credential_id: account, ended_at: at + 1.minute, ending: "replied")
    prompt = insert("mention_attempts", **values.merge(opened_at: at + 2.minutes))
    sql("DELETE FROM credentials WHERE id = $1", account)

    assert_equal [ [ account ] ], sql("SELECT credential_id FROM mention_attempts WHERE id = $1", recorded).rows
    assert_equal [ [ nil ] ], sql("SELECT credential_id FROM mention_attempts WHERE id = $1", prompt).rows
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

  test "FR-139: only one queued or claimed solutions job may use an item revision" do
    task_id = task
    at = Time.current
    item_id = insert("inbox_items", workspace_id: workspace, kind: "approval", about_kind: "task", about_id: task_id,
      choices: [ "approve" ], facts: {}, opened_at: at)
    values = { workspace_id: workspace, task_id: task_id, kind: "propose_solutions", target_kind: "inbox_item",
      target_id: item_id, seat_role: "orchestrator", queued_at: at }
    assert_rejected { insert("jobs", **values) }
    assert_rejected { insert("jobs", **values, item_revision: 0) }
    assert_rejected { insert("jobs", **values.merge(target_kind: "question"), item_revision: 1) }
    assert_rejected { insert("jobs", **values.merge(kind: "question"), item_revision: 1) }
    first = insert("jobs", **values, item_revision: 1)
    assert_rejected(ActiveRecord::RecordNotUnique) { insert("jobs", **values, item_revision: 1, state: "claimed") }
    assert_accepted { insert("jobs", **values, item_revision: 2) }
    assert_accepted { insert("jobs", **values, item_revision: 1, state: "finished") }
    sql("UPDATE jobs SET state = 'withdrawn' WHERE id = $1", first)
    assert_accepted { insert("jobs", **values, item_revision: 1) }
  end

  test "Directing agents enumerations reject values outside the contract" do
    at = Time.current
    task_id = task
    agent = seat
    message = insert("chat_messages", workspace_id: workspace, author_kind: "owner", text: "A made-up request", created_at: at)
    mention = insert("mentions", workspace_id: workspace, author_kind: "owner", owner_chat_message_id: message,
      source_chat_message_id: message, seat_id: agent, opened_at: at)
    attempt = insert("mention_attempts", workspace_id: workspace, mention_id: mention, opened_at: at, ends_at: at + 10.minutes)
    label = insert("labels", workspace_id: workspace, name: "Sample", colour: "blue")
    view = insert("views", workspace_id: workspace, name: "Sample", position: 1, layout: "list", sorting: "priority")
    tag = insert("task_tags", workspace_id: workspace, task_id: task_id, kind: "blocked", statement: "A made-up reason",
      added_by_kind: "owner", added_at: at)

    assert_rejected { sql("UPDATE mentions SET state = 'unknown' WHERE id = $1", mention) }
    assert_rejected do
      sql("UPDATE mention_attempts SET ending = 'unknown', ended_at = $2 WHERE id = $1", attempt, at + 1.minute)
    end
    assert_rejected { insert("seat_capabilities", workspace_id: workspace, seat_id: agent, capability: "unknown") }
    assert_rejected { sql("UPDATE labels SET colour = 'unknown' WHERE id = $1", label) }
    assert_rejected { sql("UPDATE views SET layout = 'unknown' WHERE id = $1", view) }
    assert_rejected { sql("UPDATE views SET grouping = 'unknown' WHERE id = $1", view) }
    assert_rejected(ActiveRecord::NotNullViolation) { sql("UPDATE views SET grouping = NULL WHERE id = $1", view) }
    assert_equal [ [ "none" ] ], sql("SELECT grouping FROM views WHERE id = $1", view).rows
    assert_rejected { sql("UPDATE views SET sorting = 'unknown' WHERE id = $1", view) }
    assert_rejected { sql("UPDATE views SET default_key = 'unknown' WHERE id = $1", view) }
    assert_rejected { sql("UPDATE task_tags SET kind = 'unknown' WHERE id = $1", tag) }
    assert_rejected { sql("UPDATE task_tags SET state = 'unknown' WHERE id = $1", tag) }
    assert_rejected { sql("UPDATE task_tags SET resolution_source = 'unknown' WHERE id = $1", tag) }
    assert_rejected { sql("UPDATE mentions SET state = 'started', rearm_required = true WHERE id = $1", mention) }
    assert_accepted { sql("UPDATE mentions SET rearm_required = true WHERE id = $1", mention) }
    refute db.column_exists?(:mentions, :entry_outcome)
    assert_equal [ [ "[]" ] ], sql("SELECT reply_outcomes::text FROM mentions WHERE id = $1", mention).rows
  end

  test "FR-136: deletion marks require clearing retained comment, tag and recommendation text" do
    at = Time.current
    task_id = task
    comment = insert("comments", workspace_id: workspace, task_id: task_id, author_kind: "owner",
      text: "A made-up comment", created_at: at)
    tag = insert("task_tags", workspace_id: workspace, task_id: task_id, kind: "warning", statement: "A made-up tag",
      downgrade_reason: "A made-up reason", added_by_kind: "owner", added_at: at)
    item = insert("inbox_items", workspace_id: workspace, kind: "approval", about_kind: "task", about_id: task_id,
      choices: [ "approve" ], facts: {}, opened_at: at, recommended_choice: "approve",
      recommendation_reason: "A made-up recommendation", suggested_value: { text: "A made-up value" })

    assert_rejected { sql("UPDATE comments SET text = NULL WHERE id = $1", comment) }
    assert_rejected { sql("UPDATE comments SET content_deleted_at = $2 WHERE id = $1", comment, at) }
    assert_rejected { sql("UPDATE task_tags SET statement = NULL WHERE id = $1", tag) }
    assert_rejected { sql("UPDATE task_tags SET statement = NULL, content_deleted_at = $2 WHERE id = $1", tag, at) }
    assert_rejected { sql("UPDATE inbox_items SET recommendation_reason = NULL WHERE id = $1", item) }
    assert_rejected do
      sql("UPDATE inbox_items SET recommendation_reason = NULL, content_deleted_at = $2 WHERE id = $1", item, at)
    end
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
