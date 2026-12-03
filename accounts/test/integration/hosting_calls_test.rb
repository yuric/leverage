require "test_helper"
require_relative "../support/hosting_stub"

# The hosting service's calls to the account service (hosting-api.md,
# "Calls to the account service"; FR-182, FR-183).
class HostingCallsTest < ActionDispatch::IntegrationTest
  include HostingStub
  include StripeStub

  PASSWORD = "a synthetic hosted passphrase"

  setup do
    @owner = User.create!(email_address: "owner@example.test", password: PASSWORD, verified_at: Time.current)
  end

  def native_token(user = @owner)
    UserSession.issue(user, "native")
  end

  # What the hosting service sends the session check: a hosting token the
  # Mac bought with its native session (gate 3).
  def hosting_token(session_token = native_token)
    session_token = native_token(session_token) if session_token.is_a?(User)
    HostingToken.mint(UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(session_token))).token
  end

  def subscribe(user, plan, status: "active")
    Subscription.create!(user: user, livemode: false, plan: plan, status: status, stripe_created_at: Time.current,
      stripe_subscription_id: "sub_#{SecureRandom.hex(4)}", current_period_end: 1.month.from_now)
  end

  def error_code
    response.parsed_body.dig("error", "code")
  end

  test "every route refuses a call without a valid identity" do
    post "/hosting/v1/sessions/check", params: JSON.generate({ session: hosting_token }), headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
    assert_equal "unauthenticated", error_code
    assert_equal "no-store", response.headers["Cache-Control"]
    get "/hosting/v1/accounts/#{@owner.id}/live-apps-limit"
    assert_response :unauthorized
    post "/hosting/v1/gate-codes/redeem", params: "{}", headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
    assert_empty @sts.calls
  end

  test "STS unreachable answers unavailable" do
    @sts.failure = true
    hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token })
    assert_response :service_unavailable
    assert_equal "unavailable", error_code
  end

  test "the session check names a live hosting token's account without extending its session" do
    session_token = native_token
    token = hosting_token(session_token)
    session_row = UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(session_token))
    expires_at = session_row.expires_at
    hosting_call("POST", "/hosting/v1/sessions/check", { session: token })
    assert_response :ok
    assert_equal({ "account_id" => @owner.id, "verified" => true, "locked" => false }, response.parsed_body)
    assert_match(Hosting::ACCOUNT_ID, response.parsed_body["account_id"])
    assert_equal expires_at, session_row.reload.expires_at
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  # Gate 3: only a hosting token passes; the native session's own token,
  # the hosting service never sees, is refused like any other.
  test "the session check refuses anything but a live hosting token" do
    session_token = native_token
    browser = UserSession.issue(@owner, "browser")
    token = hosting_token(session_token)
    payload, signature = token.delete_prefix("lht2.").split(".")
    claims = JSON.parse(Base64.urlsafe_decode64(payload))
    other_audience = Base64.urlsafe_encode64(JSON.generate(claims.merge("aud" => "leverage-accounts")), padding: false)
    ["x" * 43, browser, 42, session_token, "lht2.#{other_audience}.#{signature}", "#{token}x", token.sub("lht2.", "lht1."),
     token.sub(/.\z/) { |c| c == "A" ? "B" : "A" }]
      .each do |candidate|
        hosting_call("POST", "/hosting/v1/sessions/check", { session: candidate })
        assert_response :not_found
        assert_equal "session_invalid", error_code
      end
    travel HostingToken::LIFETIME + 1.second do
      hosting_call("POST", "/hosting/v1/sessions/check", { session: token }, time: Time.current)
      assert_response :not_found
    end
    hosting_call("POST", "/hosting/v1/sessions/check", { session: token })
    assert_response :ok
    UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(session_token)).destroy!
    hosting_call("POST", "/hosting/v1/sessions/check", { session: token })
    assert_response :not_found, "signing out ends the session's hosting tokens at once"
  end

  test "the session check reports an unverified account" do
    unverified = User.create!(email_address: "new@example.test", password: PASSWORD)
    hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token(unverified) })
    assert_response :ok
    assert_equal false, response.parsed_body["verified"]
  end

  test "request bodies are strict JSON objects of the documented fields" do
    hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token, extra: true })
    assert_response :bad_request
    assert_equal "invalid_request", error_code
    hosting_call("POST", "/hosting/v1/sessions/check", {})
    assert_response :bad_request
    hosting_call("POST", "/hosting/v1/sessions/check", ["a list"])
    assert_response :bad_request
  end

  test "a body over 16 KiB is refused before anything else" do
    hosting_call("POST", "/hosting/v1/sessions/check", { session: "x" * 17_000 })
    assert_response :content_too_large
    assert_equal "too_large", error_code
    assert_empty @sts.calls
  end

  test "the session check answers only the hosting role" do
    hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token }, role: "leverage-hosting-router")
    assert_response :unauthorized
  end

  test "the live apps limit is the hosted apps count of the account's plan features" do
    path = "/hosting/v1/accounts/#{@owner.id}/live-apps-limit"
    hosting_call("GET", path)
    assert_response :ok
    assert_equal({ "account_id" => @owner.id, "live_apps_limit" => 1 }, response.parsed_body, "No subscription has one hosted app")
    subscribe(@owner, "plus")
    hosting_call("GET", path)
    assert_equal 1, response.parsed_body["live_apps_limit"]
    PlanFeature.where(plan_key: "plus", feature: "hosted_apps").update_all(max_count: nil)
    hosting_call("GET", path)
    assert_equal 2_147_483_647, response.parsed_body["live_apps_limit"], "unlimited"
    PlanFeature.where(plan_key: "plus", feature: "hosted_apps").update_all(enabled: false, max_count: 4)
    hosting_call("GET", path)
    assert_equal 0, response.parsed_body["live_apps_limit"], "off keeps its count and answers 0"
    hosting_call("GET", path, role: "leverage-hosting-router")
    assert_response :unauthorized
  end

  test "the live apps limit of an unknown account is not found" do
    hosting_call("GET", "/hosting/v1/accounts/#{SecureRandom.uuid}/live-apps-limit")
    assert_response :not_found
    assert_equal "not_found", error_code
  end

  test "a malformed account ID is an invalid request" do
    [ "42", @owner.id.upcase, "#{@owner.id}0", "not-an-id" ].each do |account_id|
      hosting_call("GET", "/hosting/v1/accounts/#{account_id}/live-apps-limit")
      assert_response :bad_request, account_id
      assert_equal "invalid_request", error_code
    end
  end

  # Each call with an identity header costs an STS call; an address whose
  # headers keep being refused is answered 429 without asking STS.
  test "refused identities are limited per address before STS is asked" do
    @sts.status = 403
    HostingCallsController::MAX_REFUSALS.times do
      hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token })
      assert_response :unauthorized
    end
    asked = @sts.calls.size
    @sts.status = 200
    hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token })
    assert_response :too_many_requests
    assert_equal "rate_limited", error_code
    assert_equal RequestLimit::WINDOW.to_i.to_s, response.headers["Retry-After"]
    assert_equal asked, @sts.calls.size

    # Another address is not held back, and the window ends the limit.
    hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token }, headers: { "REMOTE_ADDR" => "192.0.2.7" })
    assert_response :ok
    travel RequestLimit::WINDOW + 1.second do
      hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token })
      assert_response :ok
    end
  end

  test "accepted calls are not limited" do
    (HostingCallsController::MAX_REFUSALS + 5).times do
      hosting_call("POST", "/hosting/v1/sessions/check", { session: hosting_token })
      assert_response :ok
    end
  end

  test "a gate code redeems once, for its host, from the router role only" do
    code = GateCode.issue(@owner, "pocket-to-do-7k2q.apps.example", "owner")
    hosting_call("POST", "/hosting/v1/gate-codes/redeem", { code: code, host: "pocket-to-do-7k2q.apps.example" })
    assert_response :unauthorized
    assert_equal 1, GateCode.count
    hosting_call("POST", "/hosting/v1/gate-codes/redeem", { code: code, host: "other-app-1a2b.apps.example" },
      role: "leverage-hosting-router")
    assert_response :not_found
    assert_equal "code_invalid", error_code
    hosting_call("POST", "/hosting/v1/gate-codes/redeem", { code: code, host: "pocket-to-do-7k2q.apps.example" },
      role: "leverage-hosting-router")
    assert_response :ok
    assert_equal({ "account_id" => @owner.id, "host" => "pocket-to-do-7k2q.apps.example", "role" => "owner" },
      response.parsed_body)
    hosting_call("POST", "/hosting/v1/gate-codes/redeem", { code: code, host: "pocket-to-do-7k2q.apps.example" },
      role: "leverage-hosting-router")
    assert_response :not_found
    assert_equal "code_invalid", error_code
  end

  test "a late gate code or one of a locked account is invalid" do
    late = GateCode.issue(@owner, "pocket-to-do-7k2q.apps.example", "owner")
    travel 31.seconds do
      hosting_call("POST", "/hosting/v1/gate-codes/redeem", { code: late, host: "pocket-to-do-7k2q.apps.example" },
        role: "leverage-hosting-router", time: Time.current)
      assert_response :not_found
    end
    locked = GateCode.issue(@owner, "pocket-to-do-7k2q.apps.example", "owner")
    @owner.update!(disabled_at: Time.current)
    hosting_call("POST", "/hosting/v1/gate-codes/redeem", { code: locked, host: "pocket-to-do-7k2q.apps.example" },
      role: "leverage-hosting-router")
    assert_response :not_found
    hosting_call("POST", "/hosting/v1/gate-codes/redeem", { code: "unknown", host: "pocket-to-do-7k2q.apps.example" },
      role: "leverage-hosting-router")
    assert_response :not_found
  end
end
