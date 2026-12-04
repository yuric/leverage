require "test_helper"
require_relative "gated_flow_support"

class MentionedTaskRequestTest < ActiveSupport::TestCase
  include GatedFlowSupport

  setup do
    use_scenario
    @seat = own_seat
    @body = contract_body.slice("title", "details", "criteria")
  end

  test "a named request wins over the held project and is consumed under the creation key" do
    work_project = scenario.project
    requested_project = scenario.project
    original = Task.find(assert_completed(seat_command(@seat, "add_task",
      @body.merge("project_id" => work_project.id))).result.fetch("task_id"))
    assert_completed seat_command(@seat, "claim")
    assert_equal @seat.id, original.reload.holder_seat_id
    assert_refused "add_task_limit", seat_command(@seat, "add_task", @body)
    message, mention = task_request(@seat, project: requested_project)
    body = @body.merge("mention_id" => mention.id)
    assert_refused "invalid_state", seat_command(@seat, "add_task", body.merge("project_id" => nil))

    key = new_key
    events = events_written do
      out = assert_completed seat_command(@seat, "add_task", body, key: key)
      task = Task.find(out.result.fetch("task_id"))
      assert_equal [ requested_project.id, @seat.id, "ready" ], task.attributes.values_at("project_id", "delegate_seat_id", "state")
      assert_equal task.id, message.reload.requested_task_id
      assert_equal out.result, assert_completed(seat_command(@seat, "add_task", body, key: key)).result
      assert_refused "invalid_state", seat_command(@seat, "add_task", body)
    end
    assert_equal %w[task.created task.delegated task.contract_changed task.ready], events.map(&:type)
    assert_equal mention.id, events.first.payload.fetch("mention_id")
  end

  test "a nil request project is honored and a creator without standing leaves Any agent" do
    creator = own_seat(role: "reviewer")
    scenario.review(scenario.task(state: "in_review", project: scenario.project), reviewer: creator)
    message, mention = task_request(creator)
    out = assert_completed seat_command(creator, "add_task", @body.merge("mention_id" => mention.id))
    task = Task.find(out.result.fetch("task_id"))

    assert_equal [ nil, nil, "ready" ], task.attributes.values_at("project_id", "delegate_seat_id", "state")
    assert_equal task.id, message.reload.requested_task_id
  end

  test "withdrawn, deleted and a different seat's request cannot create tasks" do
    _message, withdrawn = task_request(@seat, state: "withdrawn")
    _deleted, from_deleted = task_request(@seat, deleted: true)
    _other_message, other = task_request(own_seat)
    assert_no_difference("Task.count") do
      [ withdrawn, from_deleted, other ].each do |mention|
        assert_refused "invalid_state", seat_command(@seat, "add_task", @body.merge("mention_id" => mention.id))
      end
    end
  end

  test "a requested creation still needs Create tasks and respects the hourly limit" do
    no_create = own_seat(may_create: false)
    message, mention = task_request(no_create)
    assert_refused "forbidden", seat_command(no_create, "add_task", @body.merge("mention_id" => mention.id))
    assert_nil message.reload.requested_task_id

    Leverage::AgentTasks::RATE.times { assert_completed seat_command(@seat, "add_task", @body) }
    message, mention = task_request(@seat)
    assert_refused "add_task_limit", seat_command(@seat, "add_task", @body.merge("mention_id" => mention.id))
    assert_nil message.reload.requested_task_id
  end

  test "a text-only reply closes an unused request and restoring Create tasks does not revive it" do
    seat = own_seat(may_create: false)
    posted = assert_completed owner_command("post_chat_message",
      { "text" => "Add a made-up task", "mentioned_seat_ids" => [ seat.id ], "new_task_request" => { "project_id" => nil } })
    message = ChatMessage.find(posted.result.fetch("message_id"))
    mention = posted.result.fetch("mention_ids").sole
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
    started = assert_completed seat_command(seat, "start_mention", { "id" => mention })
    body = @body.merge("mention_id" => mention)
    assert_refused "forbidden", seat_command(seat, "add_task", body)

    assert_completed seat_command(seat, "reply_to_mention", { "id" => mention, "attempt_id" => started.result.fetch("attempt_id"),
      "text" => "Please have another agent create it." })
    assert_equal Mention.find(mention).closed_at, message.reload.request_lapsed_at
    assert_nil message.requested_task_id
    assert_completed owner_command("change_seat", { "id" => seat.id, "permissions" => { "work" => true, "deliver" => true, "create" => true } })
    assert_refused "invalid_state", seat_command(seat, "add_task", body)
  end

  test "task creation requires a started mention and an attempt whose deadline has not passed" do
    posted = assert_completed(owner_command("post_chat_message",
      { "text" => "Add a task", "mentioned_seat_ids" => [ @seat.id ], "new_task_request" => { "project_id" => nil } })).result
    mention = posted.fetch("mention_ids").sole
    message = ChatMessage.find(posted.fetch("message_id"))
    body = @body.merge("mention_id" => mention)
    assert_completed seat_command(@seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
    assert_no_difference "Task.count" do
      assert_refused "invalid_state", seat_command(@seat, "add_task", body)
      attempt = assert_completed(seat_command(@seat, "start_mention", { "id" => mention })).result.fetch("attempt_id")
      deadline = MentionAttempt.find(attempt).ends_at
      with_workspace_clock(deadline + 1.second) do
        assert_refused "invalid_state", seat_command(@seat, "add_task", body)
        assert_completed timer("mention_attempt_expiry")
        assert Mention.find(mention).rearm_required
        assert_refused "invalid_state", seat_command(@seat, "add_task", body)
        assert_completed owner_command("ask_mention_again", { "id" => mention })
        assert_refused "invalid_state", seat_command(@seat, "add_task", body)
      end
    end
    assert_nil message.reload.requested_task_id
    assert_completed seat_command(@seat, "start_mention", { "id" => mention })
    task_id = assert_completed(seat_command(@seat, "add_task", body)).result.fetch("task_id")
    assert_equal task_id, message.reload.requested_task_id
  end

  test "a request that names its attempt is refused once that attempt has ended and Ask again started another" do
    posted = assert_completed(owner_command("post_chat_message",
      { "text" => "Add a task", "mentioned_seat_ids" => [ @seat.id ], "new_task_request" => { "project_id" => nil } })).result
    mention = posted.fetch("mention_ids").sole
    message = ChatMessage.find(posted.fetch("message_id"))
    body = @body.merge("mention_id" => mention)
    assert_completed seat_command(@seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
    first = assert_completed(seat_command(@seat, "start_mention", { "id" => mention })).result.fetch("attempt_id")
    assert_completed seat_command(@seat, "fail_mention", { "id" => mention, "attempt_id" => first })
    assert_completed owner_command("ask_mention_again", { "id" => mention })
    second = assert_completed(seat_command(@seat, "start_mention", { "id" => mention })).result.fetch("attempt_id")

    # The first attempt's proposal, delayed until after the second started.
    assert_no_difference "Task.count" do
      assert_refused "invalid_state", seat_command(@seat, "add_task", body.merge("attempt_id" => first))
      assert_refused "invalid_state", seat_command(@seat, "add_task", body.merge("attempt_id" => SecureRandom.uuid))
    end
    assert_nil message.reload.requested_task_id
    task_id = assert_completed(seat_command(@seat, "add_task", body.merge("attempt_id" => second))).result.fetch("task_id")
    assert_equal task_id, message.reload.requested_task_id
  end

  test "an attempt without its mention is invalid" do
    assert_raises(Leverage::Transitions::Invalid) do
      seat_command(@seat, "add_task", @body.merge("attempt_id" => SecureRandom.uuid))
    end
  end

  private

  def with_workspace_clock(at)
    clock = Leverage::WorkspaceLock.method(:clock)
    Leverage::WorkspaceLock.define_singleton_method(:clock) { at }
    yield
  ensure
    Leverage::WorkspaceLock.define_singleton_method(:clock, clock)
  end

  def task_request(seat, project: nil, state: "started", deleted: false)
    at = scenario.database_now
    message = ChatMessage.create!(workspace_id: scenario.workspace_id, author_kind: "owner", created_at: at,
      text: (deleted ? nil : "Add a made-up task"), deleted_at: (at if deleted),
      task_requested: true, requested_project_id: project&.id)
    posted = scenario.append("chat.message_posted", subject: message, actor_kind: "owner", actor_id: scenario.owner.id,
      at: at, payload: { task_id: nil, reply_to_mention_id: nil })
    mention = Mention.create!(workspace_id: scenario.workspace_id, author_kind: "owner", seat_id: seat.id, state: state,
      owner_chat_message_id: message.id, source_chat_message_id: message.id, opened_at: at,
      closed_at: (at if state == "withdrawn"))
    scenario.append("mention.created", subject: mention, actor_kind: "owner", actor_id: scenario.owner.id, cause_id: posted.id,
      payload: { seat_id: seat.id, source_chat_message_id: message.id, source_comment_id: nil,
        owner_chat_message_id: message.id, owner_comment_id: nil, billing_project_id: nil, routed_as_orchestrator: false })
    if state == "started"
      attempt = MentionAttempt.create!(workspace_id: scenario.workspace_id, mention_id: mention.id, opened_at: at, ends_at: at + 600)
      scenario.append("mention.started", subject: mention, actor_kind: "seat", actor_id: seat.id, payload: { attempt_id: attempt.id, credential_id: nil })
    else
      scenario.append("mention.withdrawn", subject: mention, actor_kind: "owner", actor_id: scenario.owner.id)
    end
    scenario.append("chat.message_deleted", subject: message, actor_kind: "owner", actor_id: scenario.owner.id) if deleted
    [ message, mention ]
  end
end
