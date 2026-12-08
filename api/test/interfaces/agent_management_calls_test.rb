require "test_helper"
require "tmpdir"
require_relative "../support/http_calls"

# The agent calls of a seat with Manage agents (PRD FR-208, FR-209; ADR
# 0042, on by default since the owner's amendment of 2026-12-08), behind
# the kill switch LEVERAGE_AGENT_MANAGEMENT_ENABLED. Every value is made up.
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
    ENV[SWITCH] = "false"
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

  test "while the switch is off a denied release permit answers on every agent call as on an unknown path" do
    ENV[SWITCH] = "false"
    sent = headers
    Dir.mktmpdir do |folder|
      stub_const(Leverage::ReleasePermit, :BUILD, SecureRandom.uuid) do
        stub_const(Leverage::ReleasePermit, :RECORD, File.join(folder, "status.json")) do
          post "/v1/no-such-path", headers: sent, as: :json
          expected = [ response.status, response.parsed_body.dig("error", "code") ]
          assert_equal 503, expected.first
          get "/v1/agents", headers: sent
          assert_equal expected, [ response.status, response.parsed_body.dig("error", "code") ]
          post "/v1/agents", params: body, headers: sent, as: :json
          assert_equal expected, [ response.status, response.parsed_body.dig("error", "code") ]
        end
      end
    end
  end

  test "while the switch is off the owner's manage_agents and plan count get the schema's message for an unknown field" do
    ENV[SWITCH] = "false"
    owner = { "Authorization" => "Bearer #{@scenario.owner_token}" }
    connect = { "name" => "Made-up", "role" => "builder", "provider" => "codex", "model" => nil, "effort" => nil,
                "strength_rank" => nil, "credential_id" => nil }
    post "/v1/owner/seats", params: connect.merge("made_up_field" => nil), headers: owner.merge(key), as: :json
    assert_response :unprocessable_entity
    unknown = response.parsed_body.dig("error", "message")
    assert_match(/\AThe body does not match the contract: \/made_up_field /, unknown)
    post "/v1/owner/seats", params: connect.merge("manage_agents" => nil), headers: owner.merge(key), as: :json
    assert_response :unprocessable_entity
    assert_equal unknown.gsub("made_up_field", "manage_agents"), response.parsed_body.dig("error", "message")
    post "/v1/owner/seats/#{@manager.id}/change", params: { "manage_agents" => nil }, headers: owner.merge(key), as: :json
    assert_response :unprocessable_entity
    assert_equal unknown.gsub("made_up_field", "manage_agents"), response.parsed_body.dig("error", "message")
    post "/v1/owner/settings", params: { "plan_agents_count" => 3 }, headers: owner.merge(key), as: :json
    assert_response :unprocessable_entity
    assert_equal unknown.gsub("made_up_field", "plan_agents_count"), response.parsed_body.dig("error", "message")
  end

  def key = { "Idempotency-Key" => "key-#{SecureRandom.hex(8)}" }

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

  test "a seat the owner turned Manage agents off for gets 409 forbidden with the switch on or absent" do
    [ "true", nil ].each do |value|
      ENV[SWITCH] = value
      get "/v1/agents", headers: headers(@scenario.seat(role: "general", manage_agents: false))
      assert_response :conflict
      assert_response_matches_contract
      assert_equal "forbidden", response.parsed_body.fetch("code")
    end
  end

  test "a disabled, paused or added seat gets 409 forbidden on GET /v1/agents while the switch is on" do
    ENV[SWITCH] = "true"
    disabled = @scenario.seat(role: "general", enabled: false)
    paused = @scenario.seat(role: "general", paused: true)
    added = @scenario.seat(role: "builder", added_by_seat_id: @manager.id)
    [ disabled, paused, added ].each do |seat|
      get "/v1/agents", headers: headers(seat)
      assert_response :conflict
      assert_response_matches_contract
      assert_equal "forbidden", response.parsed_body.fetch("code")
    end
  end

  test "with the switch absent a seat connected before Manage agents lists its agents with the default limits" do
    ENV[SWITCH] = nil
    login = @scenario.credential(provider: "claude")
    seat = @scenario.seat(role: "orchestrator", credential: login)
    post "/v1/agents", params: { "name" => "Made-up builder", "role" => "builder", "credential_id" => login.id },
      headers: headers(seat), as: :json
    assert_response :ok
    assert_response_matches_contract
    added = response.parsed_body.dig("result", "seat_id")
    get "/v1/agents", headers: headers(seat)
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ added ], response.parsed_body.fetch("agents").map { |agent| agent.fetch("id") }
    assert_equal({ "roles" => %w[builder general], "credential_ids" => [ login.id ], "providers" => %w[claude codex gemini grok],
                   "most_at_once" => 3 }, response.parsed_body.fetch("manage_agents"))
    assert_nil response.parsed_body.fetch("agents").first.fetch("manage_agents")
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
