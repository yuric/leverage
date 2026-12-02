require "test_helper"
require_relative "../support/http_calls"

class TaskCommentsTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  setup do
    @scenario = Scenario.new
    @owner_token = @scenario.owner_token
    @builder = @scenario.seat(role: "builder")
    @builder_token = @scenario.token_for(@builder)
    @task = @scenario.task(state: "working", builder: @builder)
  end

  test "owner and holder comments appear in order without changing the briefing hash or task steps" do
    hold = @scenario.hold(@task, reason: "owner_hold")
    before = task_briefing
    previous_steps = TaskStep.where(task_id: @task.id).order(:id).pluck(:id, :closed_at)
    owner = comment(text: "  A made-up owner comment.  ")
    key = new_key
    builder = comment(text: "A made-up builder comment.", token: @builder_token, key: key)
    assert_equal builder, comment(text: "A made-up builder comment.", token: @builder_token, key: key)

    assert_equal [ "owner", nil, "A made-up owner comment." ], owner.values_at("author_kind", "author_seat_id", "text")
    assert_equal [ "seat", @builder.id ], builder.values_at("author_kind", "author_seat_id")
    assert_equal [ owner, builder ], task_page.fetch("comments")
    after = task_briefing
    assert_equal before.fetch("hash"), after.fetch("hash")
    assert_equal [ owner, builder ], after.fetch("comments")
    assert_equal previous_steps, TaskStep.where(task_id: @task.id).order(:id).pluck(:id, :closed_at)
    assert_nil hold.reload.closed_at
    assert_equal "working", @task.reload.state

    events = Event.where(task_id: @task.id, type: "comment.added").order(:seq)
    assert_equal [ owner.fetch("id"), builder.fetch("id") ], events.map(&:subject_id)
    assert_equal [ "owner", "seat" ], events.map(&:actor_kind)
    assert_equal [ nil, @builder.id ], events.map { |event| event.payload.fetch("author_seat_id") }
    assert events.all? { |event| event.subject_kind == "comment" && event.payload.keys.sort == %w[author_seat_id task_id] }
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)

    post_comment(text: "A different comment.", token: @builder_token, key: key)
    assert_response :unprocessable_entity
    assert_equal "key_reused", response.parsed_body.dig("error", "code")
  end

  test "the owner can read an applied claim renewal on the task page" do
    @scenario.with_shipped_rules
    comment(token: @builder_token)
    check = task_page.fetch("rule_checks").find { |row| row.fetch("hook") == "comment.added" }
    assert_equal [ "applied", "claim_renewed" ], check.values_at("result", "effect")
  end

  test "the current reviewer may comment and a former builder or expired reviewer may not" do
    task = @scenario.task(state: "in_review")
    reviewer = @scenario.seat(role: "reviewer")
    review = @scenario.review(task, reviewer: reviewer)
    token = @scenario.token_for(reviewer)
    note = comment(task: task, token: token)
    call("get_review_briefing", token: token, ids: { "id" => review.id })
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ note ], response.parsed_body.fetch("briefing").fetch("comments")

    post_comment(task: task, token: @scenario.token_for(Seat.find(task.builder_seat_id)))
    assert_response :conflict
    assert_equal "not_holder", response.parsed_body.dig("refusal", "code")

    review.update_columns(lease_due_at: @scenario.database_now - 1.minute)
    post_comment(task: task, token: token)
    assert_response :conflict
    assert_equal "lease_expired", response.parsed_body.dig("refusal", "code")
  end

  test "another workspace cannot comment and invalid text is refused" do
    other = Scenario.new
    foreign_task = other.task
    post_comment(task: foreign_task)
    assert_response :not_found
    post_comment(task: foreign_task, token: @builder_token)
    assert_response :not_found

    [ "", " \t\n ", "\u00a0", "x" * 4001, "hidden\0suffix", nil ].each do |invalid|
      post_comment(text: invalid)
      assert_response :unprocessable_entity
    end
    assert_empty task_page.fetch("comments")
  end

  test "a live provisional claimant and the owner can comment while the claim waits" do
    builder = @scenario.seat(role: "builder")
    token = @scenario.token_for(builder)
    other = @scenario.seat(role: "builder")
    task = @scenario.task(state: "ready")
    task.update!(holder_seat_id: builder.id)
    pending = @scenario.pending_transition(task, command: "claim", requester: builder)

    assert_equal "owner", comment(task: task).fetch("author_kind")
    assert_equal builder.id, comment(task: task, token: token).fetch("author_seat_id")
    post_comment(task: task, token: @scenario.token_for(other))
    assert_response :conflict
    assert_equal "not_holder", response.parsed_body.dig("refusal", "code")
    assert_equal "pending", pending.reload.state

    pending.update!(state: "cancelled", params: nil)
    post_comment(task: task, token: token)
    assert_response :conflict
    assert_equal "not_holder", response.parsed_body.dig("refusal", "code")
  end

  test "owner comments on retained terminal tasks and deletion removes text from comment history and receipts" do
    task = @scenario.task(state: "cancelled")
    setup_seq = Event.where(workspace_id: @scenario.workspace_id).maximum(:seq)
    key = new_key
    note = comment(task: task, key: key)
    assert_equal [ note ], task_page(task).fetch("comments")

    call("delete_task_content", token: @owner_token, key: new_key, ids: { "id" => task.id })
    assert_response :ok
    assert_empty task_page(task).fetch("comments")
    assert_includes task_page(task).fetch("events").pluck("type"), "comment.added"
    post_comment(task: task, key: key)
    assert_response :ok
    assert_equal({ "comment_id" => note.fetch("id") }, response.parsed_body.fetch("result"))
    post_comment(task: task)
    assert_response :conflict
    assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    refute_includes Command.where(workspace_id: @scenario.workspace_id, command: "add_comment").pluck(:result).to_json,
      note.fetch("text")
    erased = Comment.find(note.fetch("id"))
    assert_nil erased.text
    assert_equal task.reload.content_deleted_at, erased.content_deleted_at
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup_seq)
  end

  test "a claim receipt keeps the original briefing comments without storing their text" do
    task = @scenario.task(state: "ready")
    first = comment(task: task)
    builder = @scenario.seat(role: "builder")
    token = @scenario.token_for(builder)
    key = new_key

    call("claim_next_task", token: token, key: key)
    assert_response :ok
    assert_response_matches_contract
    result = response.parsed_body.fetch("result")
    assert_equal [ first ], result.fetch("briefing").fetch("comments")
    receipt = Command.find_by!(caller_kind: "seat", caller_id: builder.id, key: key)
    assert_equal [ first.fetch("id") ], receipt.result.fetch("briefing").fetch("comments")
    refute_includes receipt.result.to_json, first.fetch("text")

    comment(task: task, text: "This arrived after the claim.")
    call("claim_next_task", token: token, key: key)
    assert_response :ok
    assert_equal result, response.parsed_body.fetch("result")
  end

  test "deleting a project's content deletes its task comments only" do
    project = @scenario.project
    member = @scenario.task(state: "cancelled", project: project)
    removed = comment(task: member)
    kept = comment

    call("delete_project_content", token: @owner_token, key: new_key, ids: { "id" => project.id })
    assert_response :ok
    assert_response_matches_contract
    assert_empty task_page(member).fetch("comments")
    erased = Comment.find(removed.fetch("id"))
    assert_nil erased.text
    assert_equal member.reload.content_deleted_at, erased.content_deleted_at
    assert_equal [ kept ], task_page.fetch("comments")
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
  end

  private

  def post_comment(task: @task, text: "A made-up comment.", token: @owner_token, key: new_key)
    prefix = token == @owner_token ? "/v1/owner" : "/v1"
    post "#{prefix}/tasks/#{task.id}/comments", params: { text: text }, as: :json,
      headers: { "Authorization" => "Bearer #{token}", "Idempotency-Key" => key }
  end

  def comment(**args)
    post_comment(**args)
    assert_response :ok
    assert_response_matches_contract
    id = response.parsed_body.fetch("result").fetch("comment_id")
    task_page(args.fetch(:task, @task)).fetch("comments").find { |row| row.fetch("id") == id }
  end

  def task_page(task = @task)
    call("get_task", token: @owner_token, ids: { "id" => task.id })
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body
  end

  def task_briefing
    call("get_task_briefing", token: @builder_token, ids: { "id" => @task.id })
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.fetch("briefing")
  end
end
