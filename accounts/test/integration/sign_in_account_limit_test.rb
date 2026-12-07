require "test_helper"

# The per-account half of the sign-in limit (SignInLimit): failures against
# one email from many addresses slow that email down, without ever shutting
# out its owner for longer than a minute, and never on an address the owner
# has signed in from.
class SignInAccountLimitTest < ActionDispatch::IntegrationTest
  EMAIL = "owner@example.test"
  PASSWORD = "a long example passphrase"
  HOME = { "REMOTE_ADDR" => "198.51.100.7" }.freeze

  setup do
    @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    travel_to Time.utc(2026, 12, 7, 12, 0, 0)
  end

  def from(index) = { "REMOTE_ADDR" => "203.0.113.#{index % 250}" }

  def native_login(password, email: EMAIL, headers: from(0))
    post "/session", params: { session: { email_address: email, password: password } }, as: :json, headers: headers
  end

  # Wrong passwords from a new address each time, never more than the
  # per-address allowance from any one. A refusal is waited out, and each
  # wait must stay within the cap.
  def guess(count, email: EMAIL)
    waits = []
    index = 0
    while index < count
      native_login("not the password", email: email, headers: from(index + 1))
      if response.status == 429
        wait = response.headers["Retry-After"].to_i
        assert_operator wait, :>=, 1
        assert_operator wait, :<=, 60
        waits << wait
        travel_to Time.current + wait.seconds
      else
        assert_response :unauthorized
        index += 1
      end
    end
    waits
  end

  def counting_password_checks
    checks = 0
    original = User.method(:authenticate_by)
    User.define_singleton_method(:authenticate_by) do |*args, **options|
      checks += 1
      original.call(*args, **options)
    end
    yield
    checks
  ensure
    User.singleton_class.send(:remove_method, :authenticate_by)
  end

  test "failures from many addresses against one account reach a refusal before the 21st is checked" do
    codes = 25.times.map do |index|
      native_login("not the password", headers: from(index + 1))
      response.status
    end
    assert_equal [401] * 20, codes.first(20)
    assert_equal 429, codes[20]
    assert_equal "1", response.headers["Retry-After"]
  end

  test "an email with no account is slowed down the same way" do
    codes = 21.times.map do |index|
      native_login("not the password", email: "nobody@example.test", headers: from(index + 1))
      response.status
    end
    assert_equal [401] * 20 + [429], codes
    unknown = response.parsed_body

    guess(20)
    native_login("not the password", headers: from(99))
    assert_response :too_many_requests
    assert_equal unknown, response.parsed_body
  end

  test "a refused attempt never reaches the password check" do
    guess(20)
    checks = counting_password_checks do
      native_login(PASSWORD, headers: from(42))
      assert_response :too_many_requests
    end
    assert_equal 0, checks
  end

  test "the wait doubles up to a minute, and refusals never lengthen it" do
    waits = guess(40)
    assert_equal [1, 2, 4, 8, 16, 32, 60], waits.first(7)
    assert_equal [60], waits.drop(7).uniq

    native_login("not the password", headers: from(77))
    assert_response :too_many_requests
    first = response.headers["Retry-After"].to_i
    30.times do
      travel_to Time.current + 1.second
      native_login("not the password", headers: from(78))
      assert_response :too_many_requests
    end
    assert_equal first - 30, response.headers["Retry-After"].to_i
    travel_to Time.current + (first - 30).seconds
    native_login("not the password", headers: from(79))
    assert_response :unauthorized
  end

  test "the owner's correct password waits out the backoff, then signs in and clears it" do
    guess(30)
    native_login(PASSWORD, headers: from(200))
    assert_response :too_many_requests
    wait = response.headers["Retry-After"].to_i
    assert_operator wait, :<=, 60

    travel_to Time.current + wait.seconds
    native_login(PASSWORD, headers: from(200))
    assert_response :created

    20.times do |index|
      native_login("not the password", headers: from(index + 1))
      assert_response :unauthorized
    end
  end

  test "the backoff ends after fifteen quiet minutes" do
    guess(25)
    travel_to Time.current + 15.minutes
    20.times do |index|
      native_login("not the password", headers: from(index + 100))
      assert_response :unauthorized
    end
  end

  test "an address the owner signed in from is never slowed down by failures elsewhere" do
    native_login(PASSWORD, headers: HOME)
    assert_response :created
    guess(30)
    native_login("not the password", headers: from(150))
    assert_response :too_many_requests

    native_login("not the password", email: " #{EMAIL.upcase} ", headers: HOME)
    assert_response :unauthorized
    native_login(PASSWORD, headers: HOME)
    assert_response :created
  end

  test "a completed password reset lets its address sign in during a backoff" do
    guess(30)
    post "/password_reset", params: { password_reset: { email_address: EMAIL } }, as: :json, headers: HOME
    assert_response :accepted
    token = Rack::Utils.parse_query(next_mail_link.query).fetch("token")
    changed = "a different long passphrase"
    post "/password_reset/complete", params: { password_reset: { token: token, password: changed } }, as: :json, headers: HOME
    assert_response :ok

    native_login(changed, headers: from(150))
    assert_response :too_many_requests
    native_login(changed, headers: HOME)
    assert_response :created
  end

  test "wrong deletion passwords count against the account's backoff" do
    native = UserSession.issue(@user, "native")
    deletion = ->(password) do
      post "/account_deletion", params: { account_deletion: { password: password, confirmation: "delete" } }, as: :json,
        headers: { "Authorization" => "Bearer #{native}", "Accept" => "application/json" }.merge(from(1))
    end
    guess(19)
    deletion.call("not the password")
    assert_response :forbidden
    native_login("not the password", headers: from(120))
    assert_response :too_many_requests

    checks = 0
    original = User.instance_method(:authenticate)
    User.define_method(:authenticate) { |password| checks += 1; original.bind_call(self, password) }
    begin
      deletion.call(PASSWORD)
      assert_response :too_many_requests
    ensure
      User.send(:remove_method, :authenticate)
    end
    assert_equal 0, checks
    assert User.exists?(@user.id)

    travel_to Time.current + response.headers["Retry-After"].to_i.seconds
    deletion.call(PASSWORD)
    assert_response :no_content
    assert_not User.exists?(@user.id)
  end
end
