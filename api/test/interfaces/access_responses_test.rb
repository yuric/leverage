require "test_helper"
require_relative "../support/http_calls"

class AccessResponsesTest < ActionDispatch::IntegrationTest
  include HttpCalls
  include OpenapiAssertions

  setup do
    @scenario = Scenario.new
    @builder = @scenario.seat
    @token = @scenario.token_for(@builder)
    @task = @scenario.task(state: "working", builder: @builder)
    @ids = { "id" => @task.id }
  end

  test "question and access solutions are optional and validated at the HTTP boundary" do
    choices = [ { "text" => "Use the folder." }, { "text" => "Use the index." } ]
    access = choices.map.with_index { |choice, index| choice.merge("settles" => index.zero?) }
    question = { "text" => "Where?", "assumption" => "The folder.", "blocking" => true }
    ack = Leverage::Briefing.hash_for(@task, seat: @builder)
    command("acknowledge_task_briefing", @token, { "briefing_hash" => ack })
    [ [ "ask_question", question, choices ], [ "request_access", { "description" => "Read the sample." }, access ] ].each do |op, body, solutions|
      [ [], solutions.first(1), solutions * 2, solutions.map { |entry| entry.merge("text" => "x" * 201) } ].each do |invalid|
        call(op, token: @token, key: new_key, ids: @ids, body: body.merge("solutions" => invalid), check_request: false)
        assert_response :unprocessable_entity
        assert_equal "invalid", response.parsed_body.dig("error", "code")
      end
    end
    question_id = command("ask_question", @token, question.merge("solutions" => choices)).fetch("question_id")
    assert_equal choices, Question.find(question_id).solutions
    call("get_question", token: @token, ids: @ids.merge("qid" => question_id))
    assert_response_matches_contract
    assert_equal choices, response.parsed_body.fetch("solutions")
    assert_equal access, AccessRequest.find(request_access(access).fetch("rid")).solutions
    assert_nil AccessRequest.find(request_access.fetch("rid")).solutions
  end

  test "the owner sees the latest saved response and its exact read status on the access item" do
    ids = request_access
    owner = @scenario.owner_token
    command("save_access_response", owner, { "text" => "First response." }, ids: ids)
    call("get_access_response", token: @token, ids: ids)
    assert_response :ok
    command("save_access_response", owner, { "text" => "Latest response." }, ids: ids)
    call("list_inbox", token: owner)
    assert_response_matches_contract
    item = response.parsed_body.fetch("items").find { |row| row.dig("facts", "access_request_id") == ids["rid"] }
    shown = item.fetch("latest_response")
    assert_equal [ "Latest response.", nil ], shown.values_at("text", "read_at")
    assert_equal [ @builder.id, @builder.name ], [ item.dig("facts", "asking_seat_id"), item.fetch("agent_name") ]
    call("get_access_response", token: @token, ids: ids)
    assert_response :ok
    call("list_inbox", token: owner)
    assert_response_matches_contract
    latest = response.parsed_body.fetch("items").find { |row| row.fetch("id") == item.fetch("id") }.fetch("latest_response")
    assert_equal shown.except("read_at"), latest.except("read_at")
    assert latest.fetch("read_at").present?
    call("list_inbox", token: Scenario.new.owner_token)
    assert_response :ok
    assert_empty response.parsed_body.fetch("items")
  end

  test "a held task offers and marks saved responses only for their asking holder" do
    ids = request_access
    %w[First Second].each { |text| command("save_access_response", @scenario.owner_token, { "text" => text }, ids: ids) }
    responses = AccessResponse.where(access_request_id: ids.fetch("rid")).order(:created_at).to_a
    item = InboxItem.find_by!(hold_id: AccessRequest.find(ids.fetch("rid")).hold_id)
    assert_equal 3, item.revision
    other = @scenario.seat
    call("get_access_response", token: @scenario.token_for(other), ids: ids)
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "not_holder", response.parsed_body.fetch("code")
    foreign = Scenario.new
    call("get_access_response", token: foreign.token_for(foreign.seat), ids: ids)
    assert_response :not_found
    call("get_access_response", token: @token, ids: ids.merge("id" => SecureRandom.uuid))
    assert_response :not_found
    assert_empty responses.filter_map { |row| row.reload.read_at }
    assert_equal "none", Leverage::Reads::NextItem.call(other).fetch("kind")
    offered = { "kind" => "answer", "answer_kind" => "access", "task_id" => @task.id, "id" => ids.fetch("rid"), "review_id" => nil }
    assert_equal offered, Leverage::Reads::NextItem.call(@builder)
    2.times do
      call("get_access_response", token: @token, ids: ids)
      assert_response :ok
      assert_response_matches_contract
      shown = response.parsed_body.fetch("responses")
      assert_equal responses.map(&:id), shown.pluck("id")
      assert_equal %w[First Second], shown.pluck("text")
      assert shown.all? { |row| row.fetch("read_at") }
      assert_equal 5, item.reload.revision
    end
    reads = Event.where(workspace_id: @scenario.workspace_id, type: "access.response_read").order(:seq)
    assert_equal responses.map { |row| AccessRequest.response_read_key(row.id) }, reads.pluck(:command_id)
    assert_equal [ [ "app", nil ] ], reads.distinct.reorder(nil).pluck(:actor_kind, :actor_id)
    assert_equal [ ids.fetch("rid") ] * 2, reads.pluck(:subject_id)
    assert_equal "none", Leverage::Reads::NextItem.call(@builder).fetch("kind")
  end

  test "a former holder reads the saved response without marking it or revising its owner item" do
    ids = request_access
    command("save_access_response", @scenario.owner_token, { "text" => "Saved for the original seat." }, ids: ids)
    access = AccessRequest.find(ids.fetch("rid"))
    item = InboxItem.find_by!(hold_id: access.hold_id)
    revision = item.revision
    command("release_task", @token, { "reason" => "stopping" })

    assert_no_difference("Event.count") do
      call("get_access_response", token: @token, ids: ids)
      assert_response :ok
      assert_response_matches_contract
      assert_equal [ "Saved for the original seat.", nil ], response.parsed_body.fetch("responses").sole.values_at("text", "read_at")
    end
    saved = AccessResponse.find_by!(access_request_id: access.id)
    assert_nil saved.read_at
    assert_equal revision, item.reload.revision
    refute_equal "answer", Leverage::Reads::NextItem.call(@builder).fetch("kind")

    other = @scenario.task(state: "working", builder: @builder)
    refute_equal "answer", Leverage::Reads::NextItem.call(@builder).fetch("kind")
    command("release_task", @token, { "reason" => "stopping" }, ids: { "id" => other.id })
    command("cancel_task", @scenario.owner_token, {}, ids: { "id" => other.id })

    command("grant_access", @scenario.owner_token, { "access_request_id" => access.id })
    call("claim_next_task", token: @token, key: new_key)
    assert_response :ok
    assert_equal @task.id, response.parsed_body.dig("result", "task", "id")
    call("get_access_response", token: @token, ids: ids)
    assert_response :ok
    original = response.parsed_body.fetch("responses").find { |row| row.fetch("id") == saved.id }
    assert_equal "Saved for the original seat.", original.fetch("text")
    assert original.fetch("read_at")
    assert saved.reload.read_at
    assert_equal 1, Event.where(workspace_id: @scenario.workspace_id, type: "access.response_read",
      command_id: AccessRequest.response_read_key(saved.id)).count
  end

  test "a saved response is offered only while its own access hold stays open" do
    owner = @scenario.owner_token
    finished = request_access
    still_waiting = request_access
    command("save_access_response", owner, { "text" => "First reply." }, ids: finished)
    command("save_access_response", owner, { "text" => "Second reply." }, ids: still_waiting)
    assert_equal finished.fetch("rid"), Leverage::Reads::NextItem.call(@builder).fetch("id")

    command("grant_access", owner, { "note" => "The first request is settled.", "access_request_id" => finished.fetch("rid") })
    offer = Leverage::Reads::NextItem.call(@builder)
    assert_equal [ "answer", still_waiting.fetch("rid") ], offer.values_at("kind", "id")
    assert_nil AccessResponse.find_by!(access_request_id: finished.fetch("rid")).read_at

    command("cancel_task", owner, {})
    assert_equal "none", Leverage::Reads::NextItem.call(@builder).fetch("kind")
  end

  test "an earlier request-access receipt with a null result remains unchanged on retry" do
    key = new_key
    body = { "description" => "Open the sample." }
    call("request_access", token: @token, key: key, ids: @ids, body: body)
    assert_response :ok
    receipt = Command.find_by!(caller_id: @builder.id, key: key)
    receipt.update!(result: nil)
    before = Event.where(workspace_id: @scenario.workspace_id).count
    call("request_access", token: @token, key: key, ids: @ids, body: body)
    assert_response :ok
    assert_response_matches_contract
    assert_nil response.parsed_body.fetch("result")
    assert_equal before, Event.where(workspace_id: @scenario.workspace_id).count
    assert_equal 1, AccessRequest.where(task_id: @task.id).count
  end

  test "a deleted request returns no content and acknowledges nothing" do
    ids = request_access
    command("save_access_response", @scenario.owner_token, { "text" => "Sample material." }, ids: ids)
    command("cancel_task", @scenario.owner_token, {})
    command("delete_task_content", @scenario.owner_token, {})
    assert_equal "none", Leverage::Reads::NextItem.call(@builder).fetch("kind")
    call("get_access_response", token: @token, ids: ids)
    assert_response :not_found
    assert_response_matches_contract
    assert_equal 0, Event.where(workspace_id: @scenario.workspace_id, type: "access.response_read").count
  end

  private

  def command(op, token, body, ids: @ids)
    call(op, token: token, key: new_key, ids: ids, body: body)
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.fetch("result")
  end

  def request_access(solutions = nil)
    body = { "description" => "Read the sample." }
    body["solutions"] = solutions if solutions
    @ids.merge("rid" => command("request_access", @token, body).fetch("access_request_id"))
  end
end
