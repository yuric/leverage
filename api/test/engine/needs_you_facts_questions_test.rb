require "test_helper"
require_relative "entries/jobs_support"

class NeedsYouFactsQuestionsTest < ActiveSupport::TestCase
  include JobsSupport

  setup do
    use_scenario
    @builder = scenario.seat
    @task = scenario.task(state: "working", builder: @builder)
  end

  test "the temporary choice gate is removed and all Other and access routes have command handlers" do
    refute Leverage::InboxItems.const_defined?(:NOT_YET_EXECUTABLE_CHOICES, false)
    refute_respond_to Leverage::InboxItems, :executable_choices
    assert Leverage::Transitions::Table.include?("add_inbox_note")
    assert Leverage::Transitions::Table.include?("save_access_response")
    definition = Leverage::Holds.needs_you_item("access")
    assert_equal definition.fetch("choices").pluck("choice"), Leverage::Holds.item_choices(definition, {})
  end

  test "a blocking question passed on to the owner opens a Needs you item on its hold" do
    item, question = ask_question(blocking: true)

    holds = task_holds.where(closed_at: nil)
    assert_equal [ "owner_question" ], holds.pluck(:reason)
    assert_equal holds.sole.id, item.hold_id
    assert_equal({ "question_id" => question.id }, item.facts)
  end

  test "a non-blocking question passed on to the owner opens a Needs you item without a hold" do
    item, question = ask_question(blocking: false)

    assert_empty task_holds
    assert_nil item.hold_id
    assert_equal({ "question_id" => question.id }, item.facts)
  end

  test "only the builder who holds the task can request access" do
    params = { "id" => @task.id, "description" => "Read the sample folder." }
    other_builder = own_seat
    reviewer = own_seat(role: "reviewer")

    held_by_reviewer = scenario.task(state: "working", builder: reviewer)
    assert_empty events_written {
      assert_refused("not_holder", seat_command(other_builder, "request_access", params))
      assert_refused("not_holder", seat_command(reviewer, "request_access", params))
      assert_refused("forbidden", seat_command(reviewer, "request_access", params.merge("id" => held_by_reviewer.id)))
    }
    assert_empty task_holds
  end

  test "grant settles only the specified request and legacy grants require a single open request" do
    requests = [ "Read the example folder.", "Read the example index." ].map do |description|
      outcome = seat_command(@builder, "request_access", { "id" => @task.id, "description" => description })
      assert_completed outcome
      request = AccessRequest.find(outcome.result.fetch("access_request_id"))
      assert_equal [ request.id, request.hold_id, @builder.id ], outcome.result.values_at("access_request_id", "hold_id", "asking_seat_id")
      item = open_items("access_request").find_by!(hold_id: request.hold_id)
      assert_equal({ "access_request_id" => request.id, "asking_seat_id" => @builder.id }, item.facts)
      assert_equal %w[mark_access_granted save_response cancel other], item.choices
      assert_opened(item)
      request
    end

    assert_nil @task.reload.lease_due_at
    assert_equal requests.map(&:hold_id).sort, task_holds.where(closed_at: nil).ids.sort
    assert_equal [ "Read the example folder.", "Read the example index." ], task_holds.order(:opened_at).pluck(:detail)
    assert_empty events_written { assert_refused("invalid_state", owner_command("grant_access", { "id" => @task.id })) }
    granted, remaining = requests
    first_item, last_item = requests.map { |request| open_items("access_request").find_by!(hold_id: request.hold_id) }
    events = events_written do
      assert_completed owner_command("grant_access", { "id" => @task.id, "access_request_id" => granted.id, "note" => "It is ready." })
    end
    assert_equal %w[access.response_saved hold.closed inbox.resolved], events.map(&:type)
    assert_equal granted.hold_id, events.second.subject_id
    assert_grant_resolution(first_item, events.last)
    assert_equal granted.id, events.first.subject_id
    assert_equal [ true, "It is ready." ], AccessResponse.find(events.first.payload.fetch("response_id")).attributes.values_at("settles", "text")
    assert_equal [ remaining.hold_id ], task_holds.where(closed_at: nil).ids
    assert_equal [ remaining.hold_id ], open_items("access_request").pluck(:hold_id)
    assert_nil @task.reload.lease_due_at
    assert_nil @task.resume_pending_since
    assert_empty events_written { assert_refused("invalid_state", owner_command("grant_access", { "id" => @task.id, "access_request_id" => granted.id })) }
    assert_empty events_written { assert_refused("invalid_state", owner_command("save_access_response", { "id" => @task.id, "rid" => granted.id, "text" => "Late." })) }

    events = events_written { assert_completed owner_command("grant_access", { "id" => @task.id }) }
    assert_equal %w[hold.closed inbox.resolved], events.map(&:type)
    assert_equal remaining.hold_id, events.first.subject_id
    assert_grant_resolution(last_item, events.last)
    assert_empty task_holds.where(closed_at: nil)
    assert_empty open_items("access_request")
    assert @task.reload.lease_due_at
    assert @task.resume_pending_since
    assert_empty events_written { assert_refused("invalid_state", owner_command("grant_access", { "id" => @task.id })) }
  end

  test "granting access leaves other holds in place" do
    other_hold = scenario.hold(@task, reason: "owner_hold")
    assert_completed(seat_command(@builder, "request_access", { "id" => @task.id, "description" => "Read the sample folder." }))

    assert_completed(owner_command("grant_access", { "id" => @task.id }))

    assert_equal [ other_hold.id ], task_holds.where(closed_at: nil).ids
    assert_nil @task.reload.lease_due_at
    assert_nil @task.resume_pending_since
  end

  test "answering one blocking question closes only the hold for that question" do
    first = scenario.question(@task, outcome: "passed_on")
    second = scenario.question(@task, outcome: "passed_on")
    first_item, second_item = [ first, second ].map do |question|
      open_items("question_passed_on").find_by!("facts ->> 'question_id' = ?", question.id)
    end

    assert_completed(owner_command("answer_question", { "id" => second.id, "answer" => "Use the second sample." }))

    assert_equal [ second_item.hold_id ], task_holds.where.not(closed_at: nil).pluck(:id)
    assert_equal [ "open", "resolved" ], [ first_item.reload.state, second_item.reload.state ]
    assert_nil @task.reload.lease_due_at
    assert_nil @task.resume_pending_since
  end

  private

  def assert_grant_resolution(item, event)
    assert_equal [ "resolved", "owner", scenario.owner.id ], item.reload.values_at(:state, :resolved_by_kind, :resolved_by_id)
    assert_equal [ "inbox_item", item.id, "owner", scenario.owner.id ], event.values_at(:subject_kind, :subject_id, :actor_kind, :actor_id)
    assert_equal({ "choice" => "mark_access_granted" }, event.payload)
  end

  def task_holds
    Hold.where(workspace_id: scenario.workspace_id, task_id: @task.id)
  end

  def open_items(kind)
    InboxItem.where(workspace_id: scenario.workspace_id, about_kind: "task", about_id: @task.id, kind: kind, state: "open")
  end

  def ask_question(blocking:)
    assert_completed(seat_command(@builder, "acknowledge_briefing", { "id" => @task.id,
      "briefing_hash" => Leverage::Briefing.hash_for(@task, seat: @builder) }))
    assert_completed(seat_command(@builder, "ask_question", { "id" => @task.id, "text" => "Which sample comes first?",
      "assumption" => "Start with Sample A.", "blocking" => blocking }))

    items = open_items("question_passed_on")
    assert_equal 1, items.count
    item = items.sole
    question = Question.where(workspace_id: scenario.workspace_id, task_id: @task.id).sole
    assert_equal [ "passed_on", blocking ], [ question.outcome, question.blocking ]
    assert_equal %w[answer other], item.choices
    assert_opened(item)
    [ item, question ]
  end

  def assert_opened(item)
    event = Event.find_by!(workspace_id: scenario.workspace_id, type: "inbox.opened", subject_id: item.id)
    assert_equal({ "kind" => item.kind }, event.payload)
  end
end
