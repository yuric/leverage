require "test_helper"
require_relative "../support/hosted_grant_stub"

class HostedOwnerSessionTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HostedGrantStub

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
      assert_response :locked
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
        assert_response :locked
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
        assert_equal "unauthenticated", response.parsed_body.dig("error", "code")
        assert_response_matches_contract
        assert_empty Session.all
      end
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :locked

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
      assert_response :locked, "an exchange response alone cannot authorize background work"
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
        assert_response :locked
        assert_equal "workspace_locked", response.parsed_body.dig("error", "code")
        assert_response_matches_contract
      end
      assert_equal "queued", work.reload.state
      exchange
      token = response.parsed_body.dig("result", "session_token")
      deadline = Time.iso8601(response.parsed_body.dig("result", "expires_at"))
      get "/v1/join", headers: agent_headers
      assert_response :locked, "a lost exchange response leaves workers locked"
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :ok
      travel_to(deadline - 10.seconds)
      get "/v1/join", headers: agent_headers
      assert_response :ok
      travel_to(deadline, with_usec: true)
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :locked
      assert_equal "queued", work.reload.state
      post "/v1/seat/model", params: { model: "example" }, headers: agent_headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
      assert_response :locked
      exchange(local: token)
      assert_response :unauthorized
      exchange
      assert_response :ok
      replacement = response.parsed_body.dig("result", "session_token")
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :locked
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{replacement}" }
      assert_response :ok
      get "/v1/helper/next?wait=0", headers: helper_headers
      assert_response :ok
      assert_equal work.id, response.parsed_body.dig("request", "id")
      post "/v1/owner/session/sign-out", headers: { "Authorization" => "Bearer #{replacement}", "Idempotency-Key" => SecureRandom.uuid }
      assert_response :ok
      get "/v1/join", headers: agent_headers
      assert_response :locked
    end
  end

  test "a due error restart keeps its attempt and deadline while the workspace is locked" do
    scenario = Scenario.new
    scenario.owner.update!(hosted_account_id: ID)
    seat = scenario.seat(credential: scenario.credential, run_state: "running", wanted_running: true)
    helper_headers = { "Authorization" => "Bearer #{scenario.helper_token}" }
    next_request = "/v1/helper/next?wait=0"
    starts = HelperRequest.where(seat_id: seat.id, kind: "start_seat")
    restarts = Event.where(workspace_id: scenario.workspace_id, type: "seat.run_restart_queued")

    with_hosted do
      exchange
      token = response.parsed_body.dig("result", "session_token")
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :ok
      post "/v1/helper/seats/#{seat.id}/run-stopped",
        params: { credential_id: seat.credential_id, observed_at: scenario.database_now.iso8601, stop_reason: "error" },
        headers: helper_headers.merge("Idempotency-Key" => SecureRandom.uuid), as: :json
      assert_response :ok
      assert_equal "error", seat.reload.run_stop_reason
      assert seat.run_restart_due_at

      post "/v1/owner/session/sign-out",
        headers: { "Authorization" => "Bearer #{token}", "Idempotency-Key" => SecureRandom.uuid }
      assert_response :ok
      seat.update_columns(run_restart_due_at: scenario.database_now - 1.second)
      due_at = seat.reload.run_restart_due_at
      get next_request, headers: helper_headers
      assert_response :locked
      assert_equal "workspace_locked", response.parsed_body.dig("error", "code")

      2.times { Leverage::Sweep.sweep_workspace(scenario.workspace_id) }
      assert_equal [ 0, due_at, nil ], seat.reload.attributes.values_at("run_restart_attempts", "run_restart_due_at", "run_restart_request_id")
      assert_empty starts
      assert_empty restarts

      exchange
      replacement = response.parsed_body.dig("result", "session_token")
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{replacement}" }
      assert_response :ok
      2.times { Leverage::Sweep.sweep_workspace(scenario.workspace_id) }
      start = starts.sole
      assert_equal [ 1, nil, start.id ], seat.reload.attributes.values_at("run_restart_attempts", "run_restart_due_at", "run_restart_request_id")
      assert_equal start.id, restarts.sole.payload.fetch("helper_request_id")
      get next_request, headers: helper_headers
      assert_response :ok
      assert_equal start.id, response.parsed_body.dig("request", "id")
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
      assert_response :unprocessable_entity
      assert_equal "local_password_required", response.parsed_body.dig("error", "code")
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

  test "adoption checks the earlier password once and records only the two ids" do
    scenario = Scenario.new
    earlier = scenario.owner_session
    proof = { local_password: Scenario::PASSWORD }
    with_hosted do
      exchange(body: { local_password: "incorrect" }, key: "wrong-proof")
      assert_response :unprocessable_entity
      assert_equal "local_password_required", response.parsed_body.dig("error", "code")
      assert_nil scenario.owner.reload.hosted_account_id
      refute Command.exists?(workspace_id: scenario.workspace_id, key: "wrong-proof")
      exchange(body: proof, key: "adopt")
      assert_response :ok
      assert_equal ID, scenario.owner.reload.hosted_account_id
      refute Session.exists?(earlier.id)
      bindings = Event.where(workspace_id: scenario.workspace_id, type: "workspace.hosted_account_bound")
      binding = bindings.sole
      receipt = Command.find_by!(workspace_id: scenario.workspace_id, key: "adopt")
      assert_equal({ "user_id" => scenario.owner.id, "hosted_account_id" => ID }, binding.payload)
      assert_equal scenario.owner.id, binding.actor_id
      assert_equal Leverage::Idempotency.request_hash(method: "POST", path: PATH, body: "{}"), receipt.request_hash
      exchange(body: proof, key: "adopt")
      assert_response :ok
      assert response.parsed_body.dig("result", "repeated")
      assert_equal 1, bindings.count
      assert_empty Leverage::Replay.diff(scenario.workspace_id)
      assert_empty Leverage::LogAudit.call(scenario.workspace_id)
      receipt.destroy!
      assert_empty Leverage::LogAudit.call(scenario.workspace_id), "audit still recognizes adoption after receipt retention"
      scenario.owner.update!(hosted_account_id: SecureRandom.uuid)
      refute_empty Leverage::Replay.diff(scenario.workspace_id)
      exchange(body: proof)
      assert_response :forbidden
    end
  end

  test "adoption compares the earlier password verbatim including whitespace" do
    password = " " * 10
    owner = Scenario.new.owner(password: password)
    with_hosted do
      exchange(body: { local_password: password })
      assert_response :ok
      assert_equal ID, owner.reload.hosted_account_id
    end
  end

  test "a valid grant cannot adopt an ambiguous installation" do
    2.times { Scenario.new.owner }
    with_hosted do
      exchange(body: { local_password: Scenario::PASSWORD })
      assert_response :forbidden
      assert_empty User.where.not(hosted_account_id: nil)
    end
  end

  test "a presenting account's failed adoption proofs persist and escalate its retry delay" do
    Scenario.new.owner
    freeze_time do
      with_hosted do
        wrong = { local_password: "wrong" }
        correct = { local_password: Scenario::PASSWORD }
        10.times { exchange(body: wrong) }
        # Resetting the process's local sign-in counter cannot clear this account's delay.
        Leverage::Http::SignInThrottle.reset!
        exchange(body: correct)
        assert_response :too_many_requests
        assert_response_matches_contract
        assert_equal "local_password_rate_limited", response.parsed_body.dig("error", "code")
        assert_equal "60", response.headers["Retry-After"]
        attempts = HostedAdoptionAttempt.find_by!(workspace_id: User.sole.workspace_id, hosted_account_id: ID)
        assert_equal 10, attempts.failures
        assert_nil User.sole.hosted_account_id

        travel 20.seconds
        exchange(body: wrong)
        assert_response :too_many_requests
        assert_equal "40", response.headers["Retry-After"]

        [ 120, 240, 480, 900, 900 ].each do |delay|
          travel response.headers.fetch("Retry-After").to_i.seconds
          exchange(body: wrong)
          assert_response :unprocessable_entity
          exchange(body: correct)
          assert_response :too_many_requests
          assert_equal delay.to_s, response.headers["Retry-After"]
        end
        travel 900.seconds
        exchange(body: correct)
        assert_response :ok
        assert_equal ID, User.sole.hosted_account_id
        refute HostedAdoptionAttempt.exists?(attempts.id)
      end
    end
  end

  test "one hosted account's failed adoption proofs cannot delay another account's correct proof" do
    Scenario.new.owner
    other = { id: SecureRandom.uuid, email_address: @user.fetch(:email_address), email_verified: true }
    with_hosted(identity: other) do
      10.times { exchange(body: { local_password: "wrong" }) }
    end
    with_hosted do
      exchange(body: { local_password: Scenario::PASSWORD })
      assert_response :ok
      assert_equal ID, User.sole.hosted_account_id
    end
  end

  test "clock steps pause both directions and allow sign-out without resurrecting the bearer" do
    scenario = Scenario.new
    scenario.owner.update!(hosted_account_id: ID)
    with_hosted(elapsed: Leverage::Tokens::ELAPSED_US) do
      [ -1.hour, 1.hour ].each do |step|
        exchange
        token = response.parsed_body.dig("result", "session_token")
        headers = { "Authorization" => "Bearer #{token}" }
        get "/v1/owner/session", headers: headers
        assert_response :ok
        travel(step) do
          get "/v1/owner/session", headers: headers
          assert_response :locked
          assert_equal "workspace_locked", response.parsed_body.dig("error", "code")
          get "/v1/helper/next?wait=0", headers: { "Authorization" => "Bearer #{scenario.helper_token}" }
          assert_response :locked
        end
        get "/v1/owner/session", headers: headers
        assert_response :ok
        travel(step) do
          post "/v1/owner/session/sign-out", headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)
          assert_response :ok
          assert_empty Session.all
        end
        get "/v1/owner/session", headers: headers
        assert_response :unauthorized
      end
    end
  end

  test "a wall clock five seconds slow cannot extend the monotonic deadline" do
    freeze_time do
      elapsed = 1_000_000
      with_hosted(elapsed: -> { elapsed }) do
        exchange
        token = response.parsed_body.dig("result", "session_token")
        deadline = Session.sole.expires_at
        elapsed += Leverage::HostedAccount::SESSION_LIFETIME.to_i * 1_000_000
        travel_to(deadline - 5.seconds)
        get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
        assert_response :locked
        exchange(local: token)
        assert_response :unauthorized
        assert_equal deadline, Session.sole.expires_at
      end
    end
  end

  test "an offline VM restart preserves owner, helper and agent access only through the original deadline" do
    scenario = Scenario.new
    scenario.owner.update!(hosted_account_id: ID)
    seat = scenario.seat
    with_hosted do
      exchange
      token = response.parsed_body.dig("result", "session_token")
      owner_headers = { "Authorization" => "Bearer #{token}" }
      agent_headers = { "Authorization" => "Bearer #{scenario.token_for(seat)}" }
      helper_headers = { "Authorization" => "Bearer #{scenario.helper_token}" }
      deadline = Session.sole.expires_at
      get "/v1/owner/session", headers: owner_headers
      assert_response :ok

      travel_to(deadline - 1.day, with_usec: true)
      boot_id = SecureRandom.uuid
      stub_const(Leverage::Tokens, :BOOT_ID, -> { boot_id }) do
        get "/v1/helper/next?wait=0", headers: helper_headers
        assert_response :ok
        get "/v1/owner/session", headers: owner_headers
        assert_response :ok
        get "/v1/join", headers: agent_headers
        assert_response :ok
        assert_equal [ boot_id, deadline ], Session.sole.values_at(:lease_boot_id, :expires_at)

        travel_to(deadline, with_usec: true)
        get "/v1/owner/session", headers: owner_headers
        assert_response :locked
        expired_boot = boot_id = SecureRandom.uuid
        get "/v1/join", headers: agent_headers
        assert_response :locked
        exchange(local: token)
        assert_response :unauthorized
        assert_equal "device_session_expired", response.parsed_body.dig("error", "code")
        assert_response_matches_contract
        refute_equal expired_boot, Session.sole.lease_boot_id
        assert_equal deadline, Session.sole.expires_at
      end
    end
  end

  test "a reboot pauses before the owner's last use and re-anchors after the wall clock catches up" do
    freeze_time do
      with_hosted do
        exchange
        headers = { "Authorization" => "Bearer #{response.parsed_body.dig('result', 'session_token')}" }
        issued = Time.current
        get "/v1/owner/session", headers: headers
        assert_response :ok
        travel_to(issued + 3.minutes)
        get "/v1/owner/session", headers: headers
        assert_response :ok
        original = Session.sole
        boot_id = SecureRandom.uuid
        stub_const(Leverage::Tokens, :BOOT_ID, -> { boot_id }) do
          travel_to(issued + 1.minute)
          get "/v1/owner/session", headers: headers
          assert_response :locked
          assert_equal original.lease_boot_id, Session.sole.lease_boot_id

          travel_to(issued + 3.minutes - 5.seconds)
          get "/v1/owner/session", headers: headers
          assert_response :ok
          assert_equal [ boot_id, original.expires_at ], Session.sole.values_at(:lease_boot_id, :expires_at)
        end
      end
    end
  end

  test "a hosted lease upgraded without anchors re-anchors offline" do
    with_hosted do
      exchange
      token = response.parsed_body.dig("result", "session_token")
      original = Session.sole
      original.update!(lease_boot_id: nil, lease_deadline_us: nil)
      get "/v1/owner/session", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :ok
      assert_equal original.expires_at, Session.sole.expires_at
      assert_equal Leverage::Tokens::BOOT_ID.call, Session.sole.lease_boot_id
    end
  end

  test "fresh grants from the bound account can renew or replace a skewed lease without sign-out" do
    freeze_time do
      with_hosted(elapsed: -> { 1_000_000 }) do
        exchange
        token = response.parsed_body.dig("result", "session_token")
        headers = { "Authorization" => "Bearer #{token}" }
        get "/v1/owner/session", headers: headers
        assert_response :ok
        travel(-1.hour)
        get "/v1/owner/session", headers: headers
        assert_response :locked
        exchange(local: token)
        assert_response :ok
        assert_equal token, response.parsed_body.dig("result", "session_token")
        assert_equal Time.current + 7.days, Session.sole.expires_at
        get "/v1/owner/session", headers: headers
        assert_response :ok
        boot_id = SecureRandom.uuid
        stub_const(Leverage::Tokens, :BOOT_ID, -> { boot_id }) do
          get "/v1/owner/session", headers: headers
          assert_response :ok

          travel(8.days)
          get "/v1/owner/session", headers: headers
          assert_response :locked
          exchange(local: token)
          assert_response :ok
          assert_equal token, response.parsed_body.dig("result", "session_token")

          travel(2.hours)
          get "/v1/owner/session", headers: headers
          assert_response :locked
          exchange
          assert_response :ok
          replacement = response.parsed_body.dig("result", "session_token")
          refute_equal token, replacement
          get "/v1/owner/session", headers: { "Authorization" => "Bearer #{replacement}" }
          assert_response :ok
          get "/v1/owner/session", headers: headers
          assert_response :unauthorized
        end
      end
    end
  end

  test "the Mac clock can pause all callers without changing the lease or interrupting sign-out" do
    scenario = Scenario.new
    scenario.owner.update!(hosted_account_id: ID)
    with_hosted do
      exchange
      token = response.parsed_body.dig("result", "session_token")
      headers = { "Authorization" => "Bearer #{token}" }
      get "/v1/owner/session", headers: headers
      assert_response :ok
      original = Session.sole
      pause = lambda do |value, key|
        post "/v1/owner/session/clock", params: { paused: value }, headers: headers.merge("Idempotency-Key" => key), as: :json
      end
      2.times do
        pause.call(true, "pause")
        assert_response :ok
        assert_response_matches_contract
      end
      [ [ "/v1/owner/session", token ], [ "/v1/join", scenario.token_for(scenario.seat) ],
        [ "/v1/helper/next?wait=0", scenario.helper_token ] ].each do |path, bearer|
        get path, headers: { "Authorization" => "Bearer #{bearer}" }
        assert_response :locked
      end
      pause.call(false, "resume")
      assert_response :ok
      assert_equal original.attributes.slice("token_hash", "expires_at", "last_used_at", "lease_deadline_us"),
        Session.sole.attributes.slice("token_hash", "expires_at", "last_used_at", "lease_deadline_us")
      get "/v1/helper/next?wait=0", headers: { "Authorization" => "Bearer #{scenario.helper_token}" }
      assert_response :ok
      pause.call(true, "pause-again")
      assert_response :ok
      exchange(local: token)
      assert_response :ok
      assert Session.sole.clock_paused
      post "/v1/owner/session/sign-out", headers: headers.merge("Idempotency-Key" => SecureRandom.uuid)
      assert_response :ok
      assert_empty Session.all
    end
  end

  test "an accepted seat command retried after the lock writes once" do
    scenario = Scenario.new
    scenario.owner.update!(hosted_account_id: ID)
    seat = scenario.seat(provider: "claude", model: "")
    with_hosted do
      exchange
      token = response.parsed_body.dig("result", "session_token")
      owner_headers = { "Authorization" => "Bearer #{token}" }
      get "/v1/owner/session", headers: owner_headers
      assert_response :ok
      report = lambda do
        post "/v1/seat/model", params: { model: "claude-opus-5-5", effort: "high" }, as: :json,
          headers: { "Authorization" => "Bearer #{scenario.token_for(seat)}", "Idempotency-Key" => "stable-key" }
      end
      report.call
      assert_response :ok
      receipt = response.parsed_body
      post "/v1/owner/session/clock", params: { paused: true }, headers: owner_headers.merge("Idempotency-Key" => "pause"), as: :json
      assert_response :ok
      report.call
      assert_response :locked
      post "/v1/owner/session/clock", params: { paused: false }, headers: owner_headers.merge("Idempotency-Key" => "resume"), as: :json
      assert_response :ok
      report.call
      assert_equal receipt, response.parsed_body
      assert_equal 1, Event.where(workspace_id: scenario.workspace_id, command_id: "stable-key", type: "seat.changed").count
      assert_equal 1, Command.where(workspace_id: scenario.workspace_id, key: "stable-key").count
    end
  end

  test "a development build can still sign in locally after a workspace has been adopted" do
    owner = Scenario.new.owner
    with_hosted do
      exchange(body: { local_password: Scenario::PASSWORD })
      assert_response :ok
    end
    post "/v1/owner/session", params: { email_address: owner.reload.email_address, password: Scenario::PASSWORD },
      headers: { "Idempotency-Key" => SecureRandom.uuid }, as: :json
    assert_response :ok
    token = response.parsed_body.dig("result", "session_token")
    assert_nil Leverage::Tokens.find(token, kind: :owner).record.expires_at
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
