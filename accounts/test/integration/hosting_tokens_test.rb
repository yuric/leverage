require "test_helper"

# Gate 3 of the Hosted apps deploy gates: the Mac buys a short-lived token
# for the hosting service with its native session, and only that token is
# ever sent there (hosting-api.md, "Mac calls").
class HostingTokensTest < ActionDispatch::IntegrationTest
  PASSWORD = "a synthetic hosted passphrase"

  setup do
    @owner = User.create!(email_address: "owner@example.test", password: PASSWORD, verified_at: Time.current)
    @session = UserSession.issue(@owner, "native")
  end

  def mint(token = @session)
    post "/hosting_tokens", params: "{}", headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json" }
  end

  test "a native session mints a 15-minute token for the hosting service alone" do
    freeze_time do
      mint
      assert_response :created
      assert_equal "no-store", response.headers["Cache-Control"]
      body = response.parsed_body
      assert_equal "leverage-hosting", body["audience"]
      assert_equal 15.minutes.from_now.change(usec: 0).utc.iso8601, body["expires_at"]
      token = body["token"]
      assert_match(/\Alht1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}\z/, token)
      assert_operator token.length, :<=, 400
      refute_includes token, @session
      claims = JSON.parse(Base64.urlsafe_decode64(token.split(".")[1]))
      assert_equal({ "aud" => "leverage-hosting", "sub" => @owner.id, "exp" => 15.minutes.from_now.to_i },
                   claims.except("sid"))
      assert_equal @owner.id, HostingToken.session_for(token).user_id
    end
  end

  test "a token checks only within its 15 minutes" do
    mint
    token = response.parsed_body["token"]
    travel 14.minutes + 59.seconds do
      assert HostingToken.session_for(token)
    end
    travel 15.minutes do
      assert_nil HostingToken.session_for(token)
    end
  end

  test "only a live native session may mint" do
    browser = UserSession.issue(@owner, "browser")
    [browser, "x" * 43, "", "#{@session}x"].each do |token|
      mint(token)
      assert_response :unauthorized
      assert_equal "A valid Leverage credential is required.", response.parsed_body["error"]
    end
    post "/hosting_tokens", params: "{}", headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
    travel UserSession::LIFETIME + 1.minute do
      mint
      assert_response :unauthorized
    end
  end

  # The hosting service reports a locked account, and still lets its own
  # token read its deploys, so a locked account still mints.
  test "a locked account still mints and the check reports it" do
    @owner.update!(disabled_at: Time.current)
    mint
    assert_response :created
    assert HostingToken.session_for(response.parsed_body["token"]).user.disabled_at?
  end

  test "a token of a session that ended, or with altered claims, checks nothing" do
    mint
    token = response.parsed_body["token"]
    payload, mac = token.delete_prefix("lht1.").split(".")
    claims = JSON.parse(Base64.urlsafe_decode64(payload))
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current)
    forged = Base64.urlsafe_encode64(JSON.generate(claims.merge("sub" => other.id)), padding: false)
    assert_nil HostingToken.session_for("lht1.#{forged}.#{mac}")
    longer = Base64.urlsafe_encode64(JSON.generate(claims.merge("exp" => claims["exp"] + 3600)), padding: false)
    assert_nil HostingToken.session_for("lht1.#{longer}.#{mac}")
    delete "/session", headers: { "Authorization" => "Bearer #{@session}" }
    assert_response :no_content
    assert_nil HostingToken.session_for(token), "signing out ends it"
  end
end
