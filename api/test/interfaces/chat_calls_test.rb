require "test_helper"
require_relative "../support/http_calls"

class ChatCallsTest < ActionDispatch::IntegrationTest
  include HttpCalls
  include OpenapiAssertions

  setup do
    @scenario = Scenario.new
    @seat = @scenario.seat
    @token = @scenario.token_for(@seat)
  end

  test "only enabled agents can read the shared chat" do
    call("post_chat_message", token: @scenario.owner_token, key: new_key, body: { "text" => "Room text" })
    assert_response :ok
    Leverage::Contract.list("seat_roles").each do |role|
      @seat.update!(role: role)
      call("get_chat", token: @token)
      assert_response :ok
      assert_response_matches_contract
      assert_equal [ "Room text" ], response.parsed_body.fetch("messages").pluck("text")
    end
    @seat.update!(enabled: false)
    call("get_chat", token: @token)
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "forbidden", response.parsed_body.fetch("code")
    refute_includes response.body, "Room text"
  end

  %w[post_chat_message reply_to_mention reply_to_agent_mention].each do |operation|
    test "#{operation} checks the trimmed length in the command and hashes the original bytes" do
      owner = @scenario.owner_token
      ids, params, caller = {}, {}, owner
      if operation != "post_chat_message"
        call("declare_capabilities", token: @token, key: new_key, body: { "capabilities" => [ "mention" ] })
        call("post_chat_message", token: owner, key: new_key, body: { "text" => "Please check.", "mentioned_seat_ids" => [ @seat.id ] })
        id = response.parsed_body.dig("result", "mention_ids").sole
        ids = { "id" => id }
        call("start_mention", token: @token, key: new_key, ids: ids)
        params = { "attempt_id" => response.parsed_body.dig("result", "attempt_id") }
        caller = @token
        if operation == "reply_to_agent_mention"
          call("reply_to_mention", token: @token, key: new_key, ids: ids,
            body: params.merge("text" => "Please advise.", "mentions" => [ { "alias" => "owner" } ]))
          ids = { "id" => response.parsed_body.dig("result", "outcomes").sole.fetch("mention_id") }
          params, caller = {}, owner
        end
      end
      [ "", " \t\n ", "x" * 4001 ].each do |text|
        assert_no_difference("ChatMessage.count") do
          call(operation, token: caller, ids: ids, key: new_key, body: params.merge("text" => text), check_request: false)
          assert_response :conflict
          assert_response_matches_contract
          assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
        end
      end
      call(operation, token: caller, ids: ids, key: new_key, body: params.merge("text" => " " * 8000 + "x"), check_request: false)
      assert_response :unprocessable_entity
      text = "x" * 4000
      key = new_key
      call(operation, token: caller, ids: ids, key: key, body: params.merge("text" => "  #{text}  "))
      assert_response :ok
      assert_response_matches_contract
      assert_equal text, ChatMessage.order(:created_at).last.text
      call(operation, token: caller, ids: ids, key: key, body: params.merge("text" => text))
      assert_response :unprocessable_entity
      assert_equal "key_reused", response.parsed_body.dig("error", "code")
    end
  end

  test "setting a delegate from another workspace returns not found and changes nothing" do
    task = @scenario.task(state: "ready")
    foreign = Scenario.new.seat
    assert_no_difference("Event.count") do
      call("set_delegate", token: @scenario.owner_token, key: new_key, ids: { "id" => task.id },
        body: { "delegate_seat_id" => foreign.id })
      assert_response :not_found
      assert_response_matches_contract
    end
    assert_nil task.reload.delegate_seat_id
  end

  test "a deleted project refuses a New task request without posting the message" do
    project = @scenario.project
    call("delete_project_content", token: @scenario.owner_token, ids: { "id" => project.id }, key: new_key)
    assert_response :ok
    assert project.reload.content_deleted_at

    assert_no_difference [ "ChatMessage.count", "Mention.count", "Event.count" ] do
      call("post_chat_message", token: @scenario.owner_token, key: new_key,
        body: { "text" => "Please add a task", "mentioned_seat_ids" => [ @seat.id ],
          "new_task_request" => { "project_id" => project.id } })
      assert_response :conflict
      assert_response_matches_contract
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    end
  end

  test "invalid chat cursors and missing or invalid attempt query parameters are malformed" do
    %w[get_chat get_owner_chat].zip([ @token, @scenario.owner_token ]).each do |op, token|
      call(op, token: token, query: { "before" => "wrong" })
      assert_response :bad_request
      assert_response_matches_contract
    end
    [ {}, { "attempt" => "wrong" } ].each do |query|
      call("get_mention", token: @token, ids: { "id" => SecureRandom.uuid }, query: query)
      assert_response :bad_request
      assert_response_matches_contract
    end
  end
end
