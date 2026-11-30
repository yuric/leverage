require "test_helper"
require "active_support/testing/constant_stubbing"

class HostedOwnerSessionTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include ActiveSupport::Testing::ConstantStubbing

  PATH = "/v1/owner/hosted_session"
  GRANT = "lwg_#{"a" * 43}"
  ID = "dace78e1-fd40-48bd-b377-0516047a47a2"

  setup do
    Session.delete_all
    User.delete_all
    @user = { id: ID, email_address: "owner@example.test", email_verified: true }
  end

  def exchange(token: "lwg_#{SecureRandom.urlsafe_base64(32, false)}", key: SecureRandom.uuid, body: nil, local: nil)
    headers = { "Idempotency-Key" => key, "Content-Type" => "application/json" }
    headers["X-Leverage-Owner-Session"] = local if local
    headers["Authorization"] = "Bearer #{token}" if token
    post PATH, params: body&.to_json, headers: headers
  end

  # Only the actual TLS call is replaced. The verifier still constructs the
  # request, parses the hosted service's response and checks its claims.
  def with_hosted(status: "200", body: nil, &test)
    reply = body || { user: @user }.to_json
    connection = Struct.new(:use_ssl, :verify_mode, :open_timeout, :read_timeout, :write_timeout, :max_retries).new
    consumed = Set.new
    connection.define_singleton_method(:request) do |request|
      raise "unexpected verification request" unless request.method == "POST" && request.path == "/workspace_grants/redeem" &&
        /\ABearer lwg_[A-Za-z0-9_-]{43}\z/.match?(request["Authorization"]) && request["Accept"] == "application/json" &&
        use_ssl && verify_mode == OpenSSL::SSL::VERIFY_PEER
      Struct.new(:code, :body).new(consumed.add?(request["Authorization"]) ? status : "401", reply)
    end
    http = Class.new
    http.define_singleton_method(:new) do |host, port, proxy|
      raise "unexpected destination" unless host == "accounts.ageoflever.com" && port == 443 && proxy.nil?
      connection
    end
    stub_const(Leverage::HostedAccount, :HOSTED, true) do
      stub_const(Leverage::HostedAccount, :HTTP, http, &test)
    end
  end

  test "verified hosted identity binds one workspace and returns the local token once" do
    with_hosted do
      exchange(key: "first", token: GRANT)
      assert_response :ok
      assert_response_matches_contract
      first = response.parsed_body
      token = first.dig("result", "session_token")
      refute_equal GRANT, token
      assert_equal ID, User.sole.hosted_account_id
      assert Leverage::Tokens.find(token, kind: :owner)
      exchange(key: "first", token: GRANT)
      assert_response :unauthorized
      exchange(key: "first")
      assert_equal first.merge("result" => first.fetch("result").except("session_token").merge("repeated" => true)), response.parsed_body
      assert_equal 1, Session.count
      assert Leverage::Tokens.find(token, kind: :owner)
      exchange
      assert_response :ok
      assert_equal "sign_in", response.parsed_body["command"]
      refute Leverage::Tokens.find(token, kind: :owner)
      token = response.parsed_body.dig("result", "session_token")
      assert Leverage::Tokens.find(token, kind: :owner)
      assert_equal 1, User.count
      travel_to(Time.iso8601(response.parsed_body.dig("result", "expires_at")), with_usec: true)
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :unauthorized
    end
    @user[:email_address] = "changed@example.test"
    with_hosted do
      exchange
      assert_response :ok
      assert_equal "changed@example.test", User.sole.email_address
    end
    @user[:id] = SecureRandom.uuid
    with_hosted do
      exchange
      assert_response :forbidden
      assert_response_matches_contract
      assert_equal 1, Session.count
    end
  end

  test "only a fresh grant for the bound owner can extend the exact seven-day deadline" do
    freeze_time do
      with_hosted do
        exchange
        token = response.parsed_body.dig("result", "session_token")
        first_deadline = Time.iso8601(response.parsed_body.dig("result", "expires_at"))
        assert_equal Time.current + 7.days, first_deadline
        travel_to(first_deadline - 1.second)
        get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
        assert_response :ok
        assert_equal first_deadline, Session.sole.expires_at
        exchange(token: GRANT, local: token)
        assert_response :ok
        assert_response_matches_contract
        assert_equal token, response.parsed_body.dig("result", "session_token")
        renewed = Session.sole.expires_at
        assert_equal Time.current + 7.days, renewed
        travel 1.hour
        exchange(token: GRANT, local: token)
        assert_response :unauthorized
        assert_equal renewed, Session.sole.expires_at
        travel_to(renewed)
        get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
        assert_response :unauthorized
        exchange(local: token)
        assert_response :unauthorized
        assert_equal renewed, Session.sole.expires_at
        exchange
        assert_response :ok
        replacement = response.parsed_body.dig("result", "session_token")
        refute_equal token, replacement
        post "/v1/owner/session/sign-out", headers: { "Authorization" => "Bearer #{replacement}", "Idempotency-Key" => SecureRandom.uuid }
        assert_response :ok
        get "/v1/owner/session", headers: { "Authorization" => "Bearer #{replacement}" }
        assert_response :unauthorized
      end
    end
  end

  test "a late renewal cannot unlock a signed-out workspace or replace an unrelated local bearer" do
    scenario = Scenario.new
    scenario.owner.update!(hosted_account_id: ID)
    helper_headers = { "Authorization" => "Bearer #{scenario.helper_token}" }
    with_hosted do
      exchange
      token = response.parsed_body.dig("result", "session_token")
      exchange(local: token, key: "renewal")
      assert_response :ok
      post "/v1/owner/session/sign-out", headers: { "Authorization" => "Bearer #{token}", "Idempotency-Key" => SecureRandom.uuid }
      assert_response :ok
      [ "renewal", "pending-renewal" ].each do |key|
        exchange(local: token, key: key)
        assert_response :unauthorized
        assert_response_matches_contract
        assert_empty Session.all
      end
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :unauthorized

      exchange
      assert_response :ok
      replacement = response.parsed_body.dig("result", "session_token")
      refute_equal token, replacement
      [ token, Leverage::Tokens.issue(:owner), "" ].each do |unrecognized|
        exchange(local: unrecognized)
        assert_response :unauthorized
        assert Leverage::Tokens.find(replacement, kind: :owner)
      end
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :unauthorized, "an exchange response alone cannot authorize background work"
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{replacement}" }
      assert_response :ok
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :ok
    end
  end

  test "agent and helper access follows the owner's offline lease and resumes for the same tokens" do
    scenario = Scenario.new
    scenario.owner.update!(hosted_account_id: ID)
    seat = scenario.seat
    helper = scenario.helper
    agent_headers = { "Authorization" => "Bearer #{scenario.token_for(seat)}" }
    helper_headers = { "Authorization" => "Bearer #{scenario.token_for(helper)}" }
    work = scenario.helper_request(kind: "verify_credential", credential: scenario.credential)

    with_hosted do
      [ [ "/v1/join", agent_headers ], [ "/v1/next?wait=0", agent_headers ], [ "/v1/helper/next?wait=0", helper_headers ] ].each do |path, headers|
        get path, headers: headers
        assert_response :unauthorized
      end
      assert_equal "queued", work.reload.state
      exchange
      token = response.parsed_body.dig("result", "session_token")
      deadline = Time.iso8601(response.parsed_body.dig("result", "expires_at"))
      get "/v1/join", headers: agent_headers
      assert_response :unauthorized, "a lost exchange response leaves workers locked"
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :ok
      travel_to(deadline - 10.seconds)
      get "/v1/join", headers: agent_headers
      assert_response :ok
      travel_to(deadline, with_usec: true)
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :unauthorized
      assert_equal "queued", work.reload.state
      post "/v1/seat/model", params: { model: "example" }, headers: agent_headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
      assert_response :unauthorized
      exchange(local: token)
      assert_response :unauthorized
      exchange
      assert_response :ok
      replacement = response.parsed_body.dig("result", "session_token")
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :unauthorized
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{replacement}" }
      assert_response :ok
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :ok
      assert_equal work.id, response.parsed_body.dig("request", "id")
      post "/v1/owner/session/sign-out", headers: { "Authorization" => "Bearer #{replacement}", "Idempotency-Key" => SecureRandom.uuid }
      assert_response :ok
      get "/v1/join", headers: agent_headers
      assert_response :unauthorized
    end
  end

  test "hosted grants stay out of storage and request logs" do
    log = StringIO.new
    capture = ActiveSupport::Logger.new(log)
    Rails.logger.broadcast_to(capture)
    with_hosted do
      exchange(token: GRANT, key: GRANT)
      assert_response :bad_request
      exchange(token: GRANT)
      assert_response :ok
      refute_includes response.body, GRANT
      refute_includes [ User.all.to_a, Session.all.to_a, Event.all.to_a, Command.all.to_a ].to_json, GRANT
      refute_includes log.string, GRANT
    end
  ensure
    Rails.logger.stop_broadcasting_to(capture)
  end

  test "an existing development owner and session cannot claim the hosted workspace" do
    scenario = Scenario.new
    token = scenario.owner_token
    with_hosted do
      exchange
      assert_response :forbidden
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :unauthorized
      get "/v1/owner/setup"
      assert_response :not_found
      %w[/v1/owner/setup /v1/owner/session].each do |path|
        post path, params: { email_address: scenario.owner.email_address, password: "made-up-password" }, as: :json
        assert_response :not_found
      end
    end
  end

  test "missing or revoked proof and malformed or unavailable verification create no workspace" do
    with_hosted do
      exchange(token: "a" * 43)
      assert_response :unauthorized
      exchange(token: nil)
      assert_response :unauthorized
      exchange(body: { id: ID, account_url: "https://example.test/" })
      assert_response :unprocessable_entity
    end
    [ [ "401", "{}", :unauthorized ], [ "302", "{}", :service_unavailable ],
      [ "503", "{}", :service_unavailable ], [ "200", "[]", :service_unavailable ],
      [ "200", { user: @user.merge(email_verified: false) }.to_json, :unauthorized ] ].each do |status, reply, expected|
      with_hosted(status: status, body: reply) do
        exchange
        assert_response expected
        assert_response_matches_contract
      end
    end
    assert_empty User.all
  end
end
