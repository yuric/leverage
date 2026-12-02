require "test_helper"
require_relative "../support/hosting_token_keys"

# Gate 3 of the Hosted apps deploy gates: the Mac buys a short-lived token
# for the hosting service with its native session, and only that token is
# ever sent there (hosting-api.md, "Mac calls").
class HostingTokensTest < ActionDispatch::IntegrationTest
  include HostingTokenKeys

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
      assert_match(/\Alht2\.[A-Za-z0-9_-]{1,400}\.[A-Za-z0-9_-]{1,100}\z/, token)
      assert_operator token.length, :<=, 512
      refute_includes token, @session
      session_id = UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(@session)).id
      assert_equal({ "aud" => "leverage-hosting", "kid" => "dev", "sid" => session_id, "sub" => @owner.id,
                     "exp" => 15.minutes.from_now.to_i }, token_claims(token))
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
    payload, signature = token.delete_prefix("lht2.").split(".")
    claims = JSON.parse(Base64.urlsafe_decode64(payload))
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current)
    forged = Base64.urlsafe_encode64(JSON.generate(claims.merge("sub" => other.id)), padding: false)
    assert_nil HostingToken.session_for("lht2.#{forged}.#{signature}")
    longer = Base64.urlsafe_encode64(JSON.generate(claims.merge("exp" => claims["exp"] + 3600)), padding: false)
    assert_nil HostingToken.session_for("lht2.#{longer}.#{signature}")
    assert_nil HostingToken.session_for(token.sub("lht2.", "lht1.")), "the earlier HMAC form is refused"
    delete "/session", headers: { "Authorization" => "Bearer #{@session}" }
    assert_response :no_content
    assert_nil HostingToken.session_for(token), "signing out ends it"
  end

  # Another live session's payload under this token's signature: each
  # signature covers its own payload only.
  test "a signature changes nothing when the payload is swapped" do
    mint
    first = response.parsed_body["token"]
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current)
    mint(UserSession.issue(other, "native"))
    second = response.parsed_body["token"]
    assert HostingToken.session_for(first)
    assert HostingToken.session_for(second)
    assert_nil HostingToken.session_for("lht2.#{second.split(".")[1]}.#{first.split(".")[2]}")
    assert_nil HostingToken.session_for("lht2.#{first.split(".")[1]}.#{second.split(".")[2]}")
  end

  # With the signing key in hand, every claim is still checked.
  test "a correctly signed token still needs every claim right" do
    key = new_key
    use_signing_key(key, "current-1")
    row = UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(@session))
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current)
    browser = UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(UserSession.issue(@owner, "browser")))
    freeze_time do
      good = { "aud" => "leverage-hosting", "kid" => "current-1", "sid" => row.id, "sub" => @owner.id,
               "exp" => 15.minutes.from_now.to_i }
      assert_equal row, HostingToken.session_for(sign_token(key, good))
      [
        { "aud" => "leverage-accounts" }, { "kid" => "other-1" }, { "kid" => nil }, { "sub" => other.id },
        { "sid" => row.id.to_s }, { "sub" => 7 }, { "exp" => Time.current.to_i }, { "exp" => 15.minutes.from_now.to_i + 1 },
        { "exp" => 15.minutes.from_now.to_f }, { "sid" => browser.id }
      ].each do |change|
        assert_nil HostingToken.session_for(sign_token(key, good.merge(change))), change.inspect
      end
      assert_nil HostingToken.session_for(sign_token(key, good.except("aud")))
      assert_nil HostingToken.session_for("#{sign_token(key, good)}A"), "a signature in a non-canonical form"
    end
  end

  test "a token signed by a key the service does not hold is refused" do
    use_signing_key(new_key, "current-1")
    row = UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(@session))
    claims = { "aud" => "leverage-hosting", "sid" => row.id, "sub" => @owner.id, "exp" => 15.minutes.from_now.to_i }
    stranger = new_key
    assert_nil HostingToken.session_for(sign_token(stranger, claims.merge("kid" => "current-1")))
    assert_nil HostingToken.session_for(sign_token(stranger, claims.merge("kid" => "stranger-1")))
  end

  # A rotation: tokens the last key signed keep checking for their 15
  # minutes while HOSTING_TOKEN_PREVIOUS_KEYS names it.
  test "a token signed by the previous key is accepted while that key is listed" do
    old = new_key
    use_signing_key(old, "old-1")
    mint
    token = response.parsed_body["token"]
    assert_equal "old-1", token_claims(token)["kid"]

    current = new_key
    use_signing_key(current, "new-1", previous: JSON.generate([public_entry(old, "old-1")]))
    assert_equal @owner.id, HostingToken.session_for(token).user_id
    mint
    assert_equal "new-1", token_claims(response.parsed_body["token"])["kid"]
    assert HostingToken.session_for(response.parsed_body["token"])

    ["", "[]", nil].each do |none|
      use_signing_key(current, "new-1", previous: none)
      assert_nil HostingToken.session_for(token), "previous keys #{none.inspect} name none"
      mint
      assert_response :created
    end
  end

  test "a bad key configuration fails closed, never falling back" do
    mint
    token = response.parsed_body["token"]
    key = new_key
    bad = {
      "a key of another curve" => -> { use_signing_key(OpenSSL::PKey::EC.generate("secp384r1"), "current-1") },
      "a public key alone" => lambda {
        use_signing_key(key, "current-1")
        ENV["HOSTING_TOKEN_SIGNING_KEY"] = Base64.strict_encode64(key.public_to_der)
      },
      "an RSA key" => lambda {
        use_signing_key(key, "current-1")
        ENV["HOSTING_TOKEN_SIGNING_KEY"] = Base64.strict_encode64(OpenSSL::PKey::RSA.new(2048).private_to_der)
      },
      "base64 that is not strict" => lambda {
        use_signing_key(key, "current-1")
        ENV["HOSTING_TOKEN_SIGNING_KEY"] = Base64.encode64(key.private_to_der)
      },
      "a bad key id" => -> { use_signing_key(key, "Current_1") },
      "a missing key id" => -> { use_signing_key(key, "") },
      "previous keys that are not JSON" => -> { use_signing_key(key, "current-1", previous: "old-1") },
      "two previous keys" => lambda {
        use_signing_key(key, "current-1", previous: JSON.generate([public_entry(new_key, "a"), public_entry(new_key, "b")]))
      },
      "a previous private key" => lambda {
        use_signing_key(key, "current-1",
          previous: JSON.generate([{ "key_id" => "old-1", "public_key" => Base64.strict_encode64(new_key.private_to_der) }]))
      },
      "a previous key with the current key's id" => lambda {
        use_signing_key(key, "current-1", previous: JSON.generate([public_entry(new_key, "current-1")]))
      }
    }
    bad.each do |name, configure|
      configure.call
      mint
      assert_response :service_unavailable, name
      assert_equal ["error"], response.parsed_body.keys, name
      assert_nil HostingToken.session_for(token), name
    end
  end

  test "in production, without a signing key, minting answers 503 and no token checks" do
    mint
    token = response.parsed_body["token"]
    HostingToken.production = true
    ENV.delete("HOSTING_TOKEN_SIGNING_KEY")
    ENV.delete("HOSTING_TOKEN_KEY_ID")
    mint
    assert_response :service_unavailable
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal ["error"], response.parsed_body.keys
    assert_nil HostingToken.session_for(token)

    use_signing_key(new_key, "prod-1")
    mint
    assert_response :created
    assert_equal "prod-1", token_claims(response.parsed_body["token"])["kid"]
  end

  test "a generated key pair signs tokens its public entry verifies" do
    generated = HostingToken.generate_key("rotated-2")
    assert_equal "rotated-2", generated[:key_id]
    assert_equal "rotated-2", generated[:public_entry]["key_id"]
    ENV["HOSTING_TOKEN_SIGNING_KEY"] = generated[:signing_key]
    ENV["HOSTING_TOKEN_KEY_ID"] = generated[:key_id]
    HostingToken.production = true
    mint
    assert_response :created
    payload, signature = response.parsed_body["token"].delete_prefix("lht2.").split(".")
    public_key = OpenSSL::PKey.read(Base64.strict_decode64(generated[:public_entry]["public_key"]))
    refute public_key.private?
    assert public_key.verify("SHA256", Base64.urlsafe_decode64(signature), "lht2.#{payload}")
    assert_raises(ArgumentError) { HostingToken.generate_key("Not A Key Id") }
  end
end
