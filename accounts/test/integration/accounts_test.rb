require "test_helper"

class AccountsTest < ActionDispatch::IntegrationTest
  EMAIL = "member@example.test"
  PASSWORD = "a long example passphrase"
  OTHER_CLIENT = { "REMOTE_ADDR" => "198.51.100.2" }.freeze

  def register
    post "/registration", params: { registration: { email_address: EMAIL.upcase, password: PASSWORD } }, as: :json
    assert_response :accepted
    assert_nil response.get_header("Set-Cookie")
  end

  def native_login(password = PASSWORD, email: EMAIL, headers: {})
    post "/session", params: { session: { email_address: email, password: password } }, as: :json, headers: headers
  end

  def verify_email
    url = next_mail_link
    assert_equal "accounts.example.test", url.host
    assert_equal "https", url.scheme
    token = Rack::Utils.parse_query(url.query).fetch("token")
    submit_form url.request_uri, "/verification", verification: { token: token, password: PASSWORD }
    assert_redirected_to "/session/new"
  end

  def bearer(token)
    { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  test "verified identity is shared across clients, with isolated session carriers and logout" do
    register
    native_login
    assert_response :unauthorized
    verify_email
    native_login
    assert_response :created
    assert_nil response.get_header("Set-Cookie")
    native = response.parsed_body.fetch("token")
    identity = response.parsed_body.fetch("user")
    assert_equal EMAIL, identity.fetch("email_address")
    assert_equal true, identity.fetch("email_verified")
    assert_match(/\A[0-9a-f-]{36}\z/, identity.fetch("id"))
    refute_equal native, UserSession.sole.token_digest
    get "/session", headers: bearer(native)
    assert_equal identity, response.parsed_body.fetch("user")

    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    assert_redirected_to "/account"
    assert_match(/HttpOnly/i, response.get_header("Set-Cookie").to_s)
    assert_match(/SameSite=Lax/i, response.get_header("Set-Cookie").to_s)
    get "/account"
    assert_select "h1", "Your Leverage account"
    assert_select "body", /member@example.test/
    get "/session", as: :json
    assert_response :unauthorized
    delete "/session", headers: bearer(native)
    assert_response :no_content
    get "/session", headers: bearer(native)
    assert_response :unauthorized
    get "/account"
    assert_response :success
    delete "/session"
    assert_response :unprocessable_entity
    submit_form "/account", "/logout"
    assert_redirected_to "/session/new"
    assert_empty UserSession.all
  end

  test "carrier is checked at the database boundary and disabled owners cannot authenticate" do
    user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    native_login
    native = response.parsed_body.fetch("token")
    assert_nil UserSession.lookup(native, "browser")
    browser = UserSession.issue(user, "browser")
    get "/session", headers: bearer(browser)
    assert_response :unauthorized
    travel 31.days do
      get "/session", headers: bearer(native)
      assert_response :unauthorized
    end
    user.update!(disabled_at: Time.current)
    native_login
    assert_response :unauthorized
    get "/session", headers: bearer(native)
    assert_response :unauthorized
  end

  test "registration and recovery resist login CSRF and return neutral acknowledgements" do
    post "/registration", params: { registration: { email_address: EMAIL, password: PASSWORD } }
    assert_response :unprocessable_entity
    assert_empty User.all
    register
    first = response.parsed_body
    register
    assert_equal first, response.parsed_body
    assert_equal 1, User.count
    post "/password_reset", params: { password_reset: { email_address: EMAIL } }, as: :json
    assert_response :accepted
    existing = response.parsed_body
    post "/password_reset", params: { password_reset: { email_address: "unknown@example.test" } }, as: :json
    assert_equal existing, response.parsed_body
    post "/session", params: { session: { email_address: EMAIL, password: PASSWORD } }
    assert_response :unprocessable_entity
  end

  test "native registration gives the same notice before and after verification and issues no session" do
    register
    acknowledgement = response.parsed_body
    assert_equal %w[message], acknowledgement.keys
    assert_empty UserSession.all
    native_login
    assert_response :unauthorized
    assert_equal({ "error" => "Check your email and password, and verify your email before signing in." },
      response.parsed_body)

    other_password = "a different example passphrase"
    [false, true].each do |verified|
      verify_email if verified
      assert_no_difference "User.count" do
        post "/registration",
          params: { registration: { email_address: EMAIL, password: other_password } }, as: :json
        assert_response :accepted
        assert_nil response.get_header("Set-Cookie")
        assert_equal acknowledgement, response.parsed_body
      end
      assert_empty UserSession.all
      native_login(other_password)
      assert_response :unauthorized
    end

    native_login
    assert_response :created
    assert_equal true, response.parsed_body.dig("user", "email_verified")
  end

  test "registration limits leave another client eligible without sending duplicate verification mail" do
    input = { registration: { email_address: EMAIL, password: PASSWORD } }
    5.times do
      post "/registration", params: input, as: :json, headers: OTHER_CLIENT
      assert_response :accepted
    end
    acknowledgement = response.parsed_body
    post "/registration", params: input, as: :json, headers: OTHER_CLIENT
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?

    link = next_mail_link
    post "/registration", params: input, as: :json
    assert_response :accepted
    assert_equal acknowledgement, response.parsed_body
    assert_empty AccountMailRequest.all
    token = Rack::Utils.parse_query(link.query).fetch("token")
    assert_equal User.sole, User.find_by_token_for(:verify, token)
  end

  test "verification requires signup password, expires, and supports resend" do
    register
    url = next_mail_link
    token = Rack::Utils.parse_query(url.query)["token"]
    submit_form url.request_uri, "/verification", verification: { token: token, password: "wrong" }
    assert_response :unprocessable_entity
    assert_nil User.sole.verified_at
    travel 25.hours do
      submit_form url.request_uri, "/verification", verification: { token: token, password: PASSWORD }
      assert_response :unprocessable_entity
      post "/verification/resend", params: { verification: { email_address: EMAIL } }, as: :json
      assert_response :accepted
      verify_email
    end
  end

  test "cookie-less JSON resend acknowledges addresses neutrally and sends browser verification only when pending" do
    register
    next_mail_link
    resend = ->(email) do
      post "/verification/resend", params: { verification: { email_address: email } }, as: :json
      assert_empty request.cookies
      assert_response :accepted
      assert_nil response.get_header("Set-Cookie")
      assert_empty UserSession.all
      response.parsed_body
    end

    travel 1.minute do
      resend.call(EMAIL)
      assert_empty AccountMailRequest.all
      refute AccountMailRequest.deliver_next
      assert_equal 1, ActionMailer::Base.deliveries.size
    end

    travel 16.minutes do
      notice = resend.call(EMAIL)
      assert_equal({ "message" => "If your account is awaiting verification, you will receive an email." }, notice)
      assert_equal notice, resend.call("unknown@example.test")
      verify_email
      reset!
      host! "accounts.example.test"
      assert_equal notice, resend.call(EMAIL)
      assert_empty AccountMailRequest.all
      native_login
      assert_response :created
    end
  end

  test "web signup offers the privacy, terms and account deletion information" do
    get "/signup"
    assert_response :success
    assert_select "a[href=?]", "https://ageoflever.com/privacy.html", text: "Privacy"
    assert_select "a[href=?]", "https://ageoflever.com/terms.html", text: "Terms"
    assert_select "p", text: /delete your account.*account page.*Settings in Leverage for Mac/
  end

  test "password recovery is single-use, preserves identity and revokes existing sessions" do
    register
    verify_email
    native_login
    native = response.parsed_body.fetch("token")
    original_id = User.sole.id
    post "/password_reset", params: { password_reset: { email_address: EMAIL } }, as: :json
    url = next_mail_link
    token = Rack::Utils.parse_query(url.query)["token"]
    changed = { password_reset: { token: token, password: "a different long passphrase" } }
    submit_form url.request_uri, "/password_reset/complete", changed
    assert_redirected_to "/session/new"
    submit_form url.request_uri, "/password_reset/complete", changed
    assert_response :unprocessable_entity
    get "/session", headers: bearer(native)
    assert_response :unauthorized
    native_login
    assert_response :unauthorized
    native_login(changed[:password_reset][:password])
    assert_response :created
    assert_equal original_id, response.parsed_body.dig("user", "id")
  end

  test "mailbox owner can recover an unverified signup without accepting the original password" do
    register
    confirmation = next_mail_link
    original_id = User.sole.id
    old_token = Rack::Utils.parse_query(confirmation.query).fetch("token")
    submit_form confirmation.request_uri, "/verification", verification: { token: old_token, password: "wrong first password" }
    assert_response :unprocessable_entity
    assert_nil User.sole.verified_at
    post "/password_reset", params: { password_reset: { email_address: EMAIL } }, as: :json
    reset = next_mail_link
    recovery_token = Rack::Utils.parse_query(reset.query).fetch("token")
    new_password = "a different private passphrase"
    travel 21.minutes do
      post "/password_reset/complete", params: { password_reset: { token: recovery_token, password: new_password } }, as: :json
      assert_response :unprocessable_entity
    end
    post "/password_reset/complete", params: { password_reset: { token: recovery_token, password: new_password } }, as: :json
    assert_response :success
    assert_predicate User.sole, :verified_at?
    post "/verification", params: { verification: { token: old_token, password: PASSWORD } }, as: :json
    assert_response :unprocessable_entity
    native_login
    assert_response :unauthorized
    native_login(new_password)
    assert_response :created
    assert_equal original_id, response.parsed_body.dig("user", "id")
  end

  test "hosted signup and recovery entry points supply working forms" do
    submit_form "/signup", "/registration", registration: { email_address: EMAIL, password: PASSWORD }
    assert_response :accepted
    assert_equal EMAIL, User.sole.email_address
    submit_form "/forgot-password", "/password_reset", password_reset: { email_address: EMAIL }
    assert_response :accepted
    assert_equal %w[recover verify], AccountMailRequest.order(:purpose).pluck(:purpose)
  end

  test "signed-in download follows the release gate" do
    User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    previous = ENV.delete("LEVERAGE_PUBLIC_DOWNLOAD_ENABLED")
    get "/account"
    assert_select "a", text: "Download for Mac (Apple Silicon)", count: 0
    assert_select "a[href=?]", "https://ageoflever.com/", text: "Return to Age of Lever"
    assert_select "a[href=?]", "https://ageoflever.com/#beta-request", count: 0
    ENV["LEVERAGE_PUBLIC_DOWNLOAD_ENABLED"] = "true"
    get "/account"
    assert_select "a[href=?]", "https://ageoflever.com/download/mac", text: "Download for Mac (Apple Silicon)"
    assert_select "a[href=?]", "https://ageoflever.com/#beta-request", count: 0
    assert_select "a[href^=?]", "https://ageoflever.com/", text: /requirements/i
  ensure
    ENV["LEVERAGE_PUBLIC_DOWNLOAD_ENABLED"] = previous
  end

  test "failed login attempts throttle and become eligible again" do
    10.times { native_login("bad"); assert_response :unauthorized }
    native_login("bad")
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?
    travel 16.minutes do
      native_login("bad")
      assert_response :unauthorized
    end
  end

  # ADR 0050: past the account's limit, a client signs in with the account's
  # device token (PasswordLimitsTest covers the limit itself).
  test "a different client with a device token can sign in after failures targeting the same email" do
    User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    native_login
    device_token = response.parsed_body.fetch("device_token")
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    10.times do
      native_login("bad", email: " #{EMAIL.upcase} ", headers: OTHER_CLIENT)
      assert_response :unauthorized
    end
    post "/session", params: { session: { email_address: EMAIL, password: PASSWORD, device_token: device_token } }, as: :json
    assert_response :created
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    assert_redirected_to "/account"
  end

  test "only failures use the shared sign-in allowance for a client address" do
    User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    10.times do
      native_login
      assert_response :created
    end
    native_login("bad")
    assert_response :unauthorized
    failure = response.parsed_body
    8.times do |index|
      native_login("bad", email: "unknown-#{index}@example.test")
      assert_response :unauthorized
      assert_equal failure, response.parsed_body
    end
    native_login
    assert_response :created
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: "bad" }
    assert_response :unauthorized
    native_login
    assert_response :too_many_requests
  end

  test "reset and verification resend limits leave another client eligible" do
    User.create!(email_address: EMAIL, password: PASSWORD)
    { "/password_reset" => :password_reset, "/verification/resend" => :verification }.each do |path, scope|
      input = { scope => { email_address: EMAIL } }
      5.times do
        post path, params: input, as: :json, headers: OTHER_CLIENT
        assert_response :accepted
      end
      acknowledgement = response.parsed_body
      post path, params: input, as: :json, headers: OTHER_CLIENT
      assert_response :too_many_requests
      sent_link = next_mail_link
      post path, params: input, as: :json
      assert_response :accepted
      assert_equal acknowledgement, response.parsed_body
      assert_empty AccountMailRequest.all
      purpose = scope == :verification ? :verify : :recover
      token = Rack::Utils.parse_query(sent_link.query).fetch("token")
      assert_equal EMAIL, User.find_by_token_for(purpose, token).email_address
    end
  end

  test "active native validation slides the deadline up to 90 days from sign-in" do
    User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    native_login
    assert_response :created
    token = response.parsed_body.fetch("token")
    issued_at = UserSession.sole.expires_at - 30.days
    [29, 58, 87].each do |days|
      travel_to issued_at + days.days, with_usec: true do
        get "/session", headers: bearer(token)
        assert_response :success
        assert_equal EMAIL, response.parsed_body.dig("user", "email_address")
      end
    end
    assert_equal issued_at + 90.days, UserSession.sole.expires_at
    travel_to issued_at + 90.days, with_usec: true do
      get "/session", headers: bearer(token)
      assert_response :unauthorized
    end
  end

  test "browser reads do not slide the browser session deadline" do
    User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    assert_redirected_to "/account"
    expires_at = UserSession.sole.expires_at
    travel 29.days do
      get "/account"
      assert_response :success
      assert_equal expires_at, UserSession.sole.expires_at
    end
    travel 31.days do
      get "/account"
      assert_redirected_to "/session/new"
    end
  end

  test "native renewal tolerates account deletion after session lookup" do
    user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    token = UserSession.issue(user, "native")
    found_session = UserSession.lookup(token, "native")
    user.destroy!
    assert_nil found_session.renew_native
    get "/session", headers: bearer(token)
    assert_response :unauthorized
  end
end
