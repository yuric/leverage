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
