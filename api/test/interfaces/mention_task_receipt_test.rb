require "test_helper"
require_relative "../engine/entries/gated_flow_support"
require_relative "../support/http_calls"

class MentionTaskReceiptTest < ActionDispatch::IntegrationTest
  include GatedFlowSupport
  include HttpCalls
  include OpenapiAssertions

  setup do
    use_scenario
    @recipient = scenario.seat
    @other = scenario.seat
    @proposal = contract_body.slice("title", "details", "criteria")
  end

  test "a refused create followed by a lost-response retry creates one task for the request" do
    mention, attempt = requested_mention
    body = @proposal.merge("mention_id" => mention)
    assert_no_difference("Task.count") do
      call("create_task", token: token(@recipient), key: new_key, body: body.merge("project_id" => scenario.project.id))
      assert_response :conflict
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    end
    assert_nil material(mention, attempt, @recipient).fetch("requested_task_id")

    key = new_key
    id = nil
    assert_difference("Task.count", 1) do
      2.times do
        call("create_task", token: token(@recipient), key: key, body: body)
        assert_response :ok
        created = response.parsed_body.dig("result", "task_id")
        assert created
        id ||= created
        assert_equal id, created
      end
      call("create_task", token: token(@recipient), key: new_key, body: body)
      assert_response :conflict
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    end
    receipt = material(mention, attempt, @recipient)
    assert_nil receipt.fetch("task_request")
    assert_equal id, receipt.fetch("requested_task_id")
  end

  test "a pending task's id reaches its recipient's material and owner card alone" do
    orchestrator = online_orchestrator
    model_rule
    declare(orchestrator)
    mention, attempt = requested_mention
    call("create_task", token: token(@recipient), key: new_key, body: @proposal.merge("mention_id" => mention))
    assert_response :accepted
    task = Task.find_by!(workspace_id: scenario.workspace_id, title: @proposal.fetch("title"))
    assert_equal "backlog", task.state
    receipt = material(mention, attempt, @recipient)
    assert_nil receipt.fetch("task_request")
    assert_equal task.id, receipt.fetch("requested_task_id")
    assert_completed owner_command("change_seat", { "id" => @recipient.id, "permissions" =>
      { "work" => true, "deliver" => true, "create" => false } })
    assert_equal task.id, material(mention, attempt, @recipient).fetch("requested_task_id")

    call("get_mention", token: token(@other), ids: { "id" => mention }, query: { "attempt" => attempt })
    assert_response :conflict
    assert_equal "forbidden", response.parsed_body.fetch("code")
    refute_includes response.body, task.id

    call("reply_to_mention", token: token(@recipient), ids: { "id" => mention }, key: new_key,
      body: { "attempt_id" => attempt, "text" => "I submitted the task proposal.", "new_task_id" => task.id,
        "mentions" => [ { "alias" => "orchestrator" } ] })
    assert_response :ok
    result = response.parsed_body.fetch("result")
    child = result.fetch("outcomes").sole.fetch("mention_id")
    child_attempt = start(orchestrator, child)
    child_material = material(child, child_attempt, orchestrator)
    assert_equal "agent", child_material.fetch("kind")
    refute child_material.key?("requested_task_id")
    refute_includes response.body, task.id

    [ @recipient, @other, orchestrator ].each do |seat|
      call("get_chat", token: token(seat))
      assert_response :ok
      assert_matches_component("ChatPage", response.parsed_body)
      refute_includes response.body, "requested_task_id"
      refute_includes response.body, task.id
    end

    call("get_owner_chat", token: scenario.owner_token)
    assert_response :ok
    assert_matches_component("OwnerChatPage", response.parsed_body)
    reply = response.parsed_body.fetch("messages").find { |row| row.dig("message", "id") == result.fetch("reply_id") }
    assert_equal task.id, reply.dig("requested_task", "id")
    assert_equal "backlog", task.reload.state
  end

  private

  def token(seat) = scenario.token_for(seat)

  def declare(seat)
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
  end

  def start(seat, mention)
    assert_completed(seat_command(seat, "start_mention", { "id" => mention })).result.fetch("attempt_id")
  end

  def requested_mention
    declare(@recipient)
    outcome = assert_completed owner_command("post_chat_message", { "text" => "Please add the example task.",
      "mentioned_seat_ids" => [ @recipient.id ], "new_task_request" => { "project_id" => nil } })
    mention = outcome.result.fetch("mention_ids").sole
    [ mention, start(@recipient, mention) ]
  end

  def material(mention, attempt, seat)
    call("get_mention", token: token(seat), ids: { "id" => mention }, query: { "attempt" => attempt })
    assert_response :ok
    assert_matches_component("MentionMaterial", response.parsed_body)
    response.parsed_body
  end
end
