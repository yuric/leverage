require "test_helper"
require_relative "../support/http_calls"

# The agent calls of a seat with Manage agents (PRD FR-208, FR-209,
# proposed; ADR 0042), behind LEVERAGE_AGENT_MANAGEMENT_ENABLED. Every
# value is made up.
class AgentManagementCallsTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  SWITCH = Leverage::AgentManagement::SWITCH

  setup do
    @scenario = Scenario.new
    @scenario.owner
    @scenario.workspace.update!(plan_agents_count: nil, plan_agents_count_sent_at: @scenario.database_now)
    @grant = { "roles" => [ "builder" ], "credential_ids" => [], "providers" => [ "codex" ], "most_at_once" => 2 }
    @manager = @scenario.seat(role: "general", strength_rank: 2, manage_agents: @grant)
    @saved = ENV.fetch(SWITCH, nil)
  end

  teardown { ENV[SWITCH] = @saved }

  def headers(seat = @manager)
    { "Authorization" => "Bearer #{@scenario.token_for(seat)}", "Idempotency-Key" => "key-#{SecureRandom.hex(8)}" }
  end

  def body = { "name" => "Made-up agent", "role" => "builder", "provider" => "codex" }

  test "while the switch is off every agent call answers 404 as an unknown path, with or without a token" do
    ENV[SWITCH] = nil
    id = @scenario.seat(role: "builder").id
    unknown = ->(path) { post path, headers: headers, as: :json }
    unknown.call("/v1/no-such-path")
    expected = [ response.status, response.parsed_body.dig("error", "code") ]
    assert_equal [ 404, "not_found" ], expected
    calls = [ [ :get, "/v1/agents" ], [ :post, "/v1/agents" ] ] +
      %w[change pause resume remove landing-prompt].map { |action| [ :post, "/v1/agents/#{id}/#{action}" ] }
    calls.each do |verb, path|
      [ headers, {} ].each do |sent|
        public_send(verb, path, params: (body if verb == :post), headers: sent, as: (:json if verb == :post))
        assert_equal expected, [ response.status, response.parsed_body.dig("error", "code") ], "#{verb} #{path}"
      end
    end
    assert_equal 0, Seat.where(added_by_seat_id: @manager.id).count
    assert_not Event.where(actor_kind: "seat", actor_id: @manager.id).exists?
  end

  test "a seat's change of its agent's name to another agent's token is 422 invalid" do
    ENV[SWITCH] = "true"
    post "/v1/agents", params: body, headers: headers, as: :json
    first = response.parsed_body.dig("result", "seat_id")
    post "/v1/agents", params: body.merge("name" => "Made-up agent two"), headers: headers, as: :json
    token = response.parsed_body.dig("result", "seat_token")
    assert token
    post "/v1/agents/#{first}/change", params: { "name" => token }, headers: headers, as: :json
    assert_response :unprocessable_entity
    assert_equal "invalid", response.parsed_body.dig("error", "code")
    assert_equal "Made-up agent", Seat.find(first).name
  end

  test "a seat without Manage agents gets 404 even with the switch on" do
    ENV[SWITCH] = "true"
    get "/v1/agents", headers: headers(@scenario.seat(role: "general"))
    assert_response :not_found
  end

  test "with the switch on a seat connects an agent, gets its prompt once and lists only its own agents" do
    ENV[SWITCH] = "true"
    host! "leverage.example.test:41320"
    @scenario.seat(role: "builder")
    post "/v1/agents", params: body, headers: headers, as: :json
    assert_response :ok
    assert_response_matches_contract
    result = response.parsed_body.fetch("result")
    token = result.fetch("seat_token")
    assert_includes result.fetch("text"), "Join Leverage at http://leverage.example.test:41320 with token #{token}."

    get "/v1/agents", headers: headers
    assert_response :ok
    assert_response_matches_contract
    agents = response.parsed_body.fetch("agents")
    assert_equal [ result.fetch("seat_id") ], agents.map { |agent| agent.fetch("id") }
    assert_equal [ @manager.id ], agents.map { |agent| agent.fetch("added_by_seat_id") }
    assert_equal @grant, response.parsed_body.fetch("manage_agents")

    get "/v1/join", headers: { "Authorization" => "Bearer #{token}" }
    assert_response :ok
    assert_equal @manager.id, response.parsed_body.fetch("added_by_seat_id")
  end
end
