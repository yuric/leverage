require "test_helper"

# Wrong passwords are limited per client address and, without the account's
# device token, per account as well (FR-051, ADR 0050).
class PasswordLimitsTest < ActionDispatch::IntegrationTest
  EMAIL = "owner@example.test"
  PASSWORD = "a long example passphrase"
  OWNER = { "REMOTE_ADDR" => "192.0.2.10" }.freeze

  setup do
    @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
  end

  def client(index)
    { "REMOTE_ADDR" => "198.51.100.#{index + 1}" }
  end

  def native_login(password = PASSWORD, email: EMAIL, device_token: nil, headers: {})
    input = { email_address: email, password: password, device_token: device_token }.compact
    post "/session", params: { session: input }, as: :json, headers: headers
  end

  # Ten wrong passwords for the account, each from an address of its own.
  def fail_from_many_addresses(email: EMAIL, count: 10)
    count.times do |index|
      native_login("not the password", email: email, headers: client(index))
      assert_response :unauthorized
    end
  end

  def device_token_from_sign_in
    native_login(headers: OWNER)
    assert_response :created
    response.parsed_body.fetch("device_token").tap { |token| assert_kind_of String, token }
  end

  def delete_natively(token, password:, device_token: nil, headers: {})
    input = { password: password, confirmation: "delete", device_token: device_token }.compact
    post "/account_deletion", params: { account_deletion: input }, as: :json,
      headers: headers.merge("Authorization" => "Bearer #{token}", "Accept" => "application/json")
  end

  test "wrong passwords from many addresses reach the account's limit" do
    fail_from_many_addresses
    native_login("not the password", headers: client(20))
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?
    assert_equal "Too many requests. Try again in 15 minutes.", response.parsed_body.fetch("error")
  end

  test "an address with no account is limited the same way" do
    fail_from_many_addresses(email: "nobody@example.test")
    native_login("not the password", email: " NOBODY@example.test ", headers: client(20))
    assert_response :too_many_requests
  end

  test "a right password without a device token is refused until the account's window ends" do
    fail_from_many_addresses
    native_login(headers: client(20))
    assert_response :too_many_requests
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    assert_response :too_many_requests
    travel 14.minutes do
      native_login(headers: client(21))
      assert_response :too_many_requests
    end
    travel 16.minutes do
      native_login(headers: client(22))
      assert_response :created
    end
  end

  test "the account's window resets after 15 minutes" do
    fail_from_many_addresses
    travel 16.minutes do
      fail_from_many_addresses
      native_login("not the password", headers: client(20))
      assert_response :too_many_requests
    end
  end

  test "a successful sign-in uses none of the account's allowance" do
    9.times do |index|
      native_login("not the password", headers: client(index))
      assert_response :unauthorized
    end
    3.times do |index|
      native_login(headers: client(30 + index))
      assert_response :created
    end
    native_login("not the password", headers: client(40))
    assert_response :unauthorized
    native_login("not the password", headers: client(41))
    assert_response :too_many_requests
  end

  test "a device token from an earlier sign-in exempts the owner from the account's limit" do
    device_token = device_token_from_sign_in
    fail_from_many_addresses
    native_login(headers: client(20))
    assert_response :too_many_requests

    native_login(device_token: device_token, headers: OWNER)
    assert_response :created
    renewed = response.parsed_body.fetch("device_token")
    native_login(device_token: renewed, headers: OWNER)
    assert_response :created
  end

  test "the browser keeps its device token in a cookie and is exempt with it" do
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    assert_redirected_to "/account"
    cookie = response.get_header("Set-Cookie").to_s
    assert_match(/_leverage_device=/, cookie)
    assert_match(/HttpOnly/i, cookie)
    assert_match(/SameSite=Lax/i, cookie)

    fail_from_many_addresses
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    assert_redirected_to "/account"
  end

  test "someone who knows only the email address cannot keep a device-token holder out" do
    device_token = device_token_from_sign_in
    fail_from_many_addresses
    3.times do |round|
      12.times do |index|
        native_login("not the password", headers: client(100 + (round * 12) + index))
        assert_response :too_many_requests
      end
      native_login(device_token: device_token, headers: OWNER)
      assert_response :created, "round #{round}"
      device_token = response.parsed_body.fetch("device_token")
    end
  end

  test "a device token is still limited per address" do
    device_token = device_token_from_sign_in
    10.times do
      native_login("not the password", device_token: device_token, headers: OWNER)
      assert_response :unauthorized
    end
    native_login(device_token: device_token, headers: OWNER)
    assert_response :too_many_requests
    native_login(device_token: device_token, headers: client(50))
    assert_response :created
  end

  test "a device token counts no attempt against the account" do
    device_token = device_token_from_sign_in
    10.times do |index|
      native_login("not the password", device_token: device_token, headers: client(index))
      assert_response :unauthorized
    end
    native_login(headers: client(20))
    assert_response :created
  end

  test "a token of another account, a malformed one or one a reset has ended does not exempt" do
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current)
    native_login(email: other.email_address, headers: client(60))
    other_token = response.parsed_body.fetch("device_token")
    ended = device_token_from_sign_in
    @user.update!(password: "a different long passphrase")

    fail_from_many_addresses
    [other_token, ended, "#{ended}x", "x" * 2000, ""].each do |token|
      native_login("a different long passphrase", device_token: token, headers: client(70))
      assert_response :too_many_requests
    end
    post "/session", params: { session: { email_address: EMAIL, password: "x", device_token: { "a" => "b" } } },
      as: :json, headers: client(71)
    assert_response :too_many_requests
  end

  test "a completed password reset issues a device token and ends the account's window" do
    fail_from_many_addresses
    post "/password_reset", params: { password_reset: { email_address: EMAIL } }, as: :json, headers: OWNER
    url = next_mail_link
    token = Rack::Utils.parse_query(url.query).fetch("token")
    changed = "a different long passphrase"
    submit_form url.request_uri, "/password_reset/complete", password_reset: { token: token, password: changed }
    assert_redirected_to "/session/new"
    assert_match(/_leverage_device=/, response.get_header("Set-Cookie").to_s)

    native_login(changed, headers: client(20))
    assert_response :created
  end

  test "a native password reset answers a device token" do
    post "/password_reset", params: { password_reset: { email_address: EMAIL } }, as: :json, headers: OWNER
    token = Rack::Utils.parse_query(next_mail_link.query).fetch("token")
    changed = "a different long passphrase"
    post "/password_reset/complete", params: { password_reset: { token: token, password: changed } }, as: :json,
      headers: OWNER
    assert_response :ok
    device_token = response.parsed_body.fetch("device_token")

    fail_from_many_addresses
    native_login(changed, device_token: device_token, headers: OWNER)
    assert_response :created
  end

  test "wrong deletion passwords count against the account unless the request carries its device token" do
    device_token = device_token_from_sign_in
    session = UserSession.issue(@user, "native")
    10.times do |index|
      delete_natively(session, password: "not the password", headers: client(index))
      assert_response :forbidden
    end
    native_login(headers: client(20))
    assert_response :too_many_requests
    delete_natively(session, password: PASSWORD, headers: client(21))
    assert_response :too_many_requests
    assert User.exists?(@user.id)

    delete_natively(session, password: PASSWORD, device_token: device_token, headers: OWNER)
    assert_response :no_content
    refute User.exists?(@user.id)
  end

  test "wrong deletion passwords that carry the device token count per address only" do
    device_token = device_token_from_sign_in
    session = UserSession.issue(@user, "native")
    10.times do |index|
      delete_natively(session, password: "not the password", device_token: device_token, headers: client(index))
      assert_response :forbidden
    end
    native_login(headers: client(20))
    assert_response :created
  end

  test "a sign-in reply that sets no cookie for the Mac carries its device token" do
    native_login(headers: OWNER)
    assert_response :created
    assert_nil response.get_header("Set-Cookie")
    token = response.parsed_body.fetch("device_token")
    assert token.present?
    refute_includes Base64.urlsafe_decode64(token.split("--").first), @user.password_salt
  end

  test "account-limit refusals do not use up the client address's allowance" do
    device_token = device_token_from_sign_in
    fail_from_many_addresses
    12.times do
      native_login("not the password", headers: OWNER)
      assert_response :too_many_requests
    end
    native_login(device_token: device_token, headers: OWNER)
    assert_response :created

    other_ip = client(80)
    12.times do
      native_login("not the password", headers: other_ip)
      assert_response :too_many_requests
    end
    post "/password_reset", params: { password_reset: { email_address: EMAIL } }, as: :json, headers: OWNER
    token = Rack::Utils.parse_query(next_mail_link.query).fetch("token")
    changed = "a different long passphrase"
    post "/password_reset/complete", params: { password_reset: { token: token, password: changed } }, as: :json,
      headers: OWNER
    assert_response :ok

    native_login(changed, headers: other_ip)
    assert_response :created
  end
end
