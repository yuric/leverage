require "test_helper"

# GET /subscription/checkout: whether one Checkout attempt the app opened is
# still open (FR-010). The app names the attempt by the plan and expiry the
# service gave it. The read changes nothing, here or at Stripe, so the app
# can ask it on every poll without ever ending another attempt.
class CheckoutStatusTest < ActionDispatch::IntegrationTest
  include StripeStub

  setup do
    @user = User.create!(email_address: "waiting@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
  end

  def ask(plan:, expires_at:, token: @token)
    get "/subscription/checkout", params: { plan: plan, expires_at: expires_at.utc.iso8601 },
      headers: { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def attempt(user: @user, plan: "plus", status: "open", expires_at: 1.hour.from_now.change(usec: 0), session: "cs_test_#{SecureRandom.hex(4)}")
    CheckoutAttempt.create!(user: user, livemode: false, plan: plan, status: status, stripe_session_id: session, expires_at: expires_at,
      public_id: SecureRandom.uuid)
  end

  def rows = CheckoutAttempt.order(:id).pluck(:id, :status, :expires_at)

  test "an open attempt before its expiry is open, read from the service's row alone" do
    open = attempt

    ask(plan: "plus", expires_at: open.expires_at)

    assert_response :ok
    assert_equal({ "checkout" => { "id" => open.public_id, "plan" => "plus", "expires_at" => open.expires_at.utc.iso8601, "status" => "open" } }, response.parsed_body)
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "an attempt a newer Checkout replaced is expired, and the newer one stays open and untouched" do
    replaced = attempt(plan: "plus", status: "expired")
    newer = attempt(plan: "pro", expires_at: 2.hours.from_now.change(usec: 0))
    before = rows

    ask(plan: "plus", expires_at: replaced.expires_at)
    assert_response :ok
    assert_equal "expired", response.parsed_body.dig("checkout", "status")

    ask(plan: "pro", expires_at: newer.expires_at)
    assert_equal "open", response.parsed_body.dig("checkout", "status")
    assert_equal before, rows
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "a completed attempt is complete" do
    paid = attempt(status: "complete")

    ask(plan: "plus", expires_at: paid.expires_at)

    assert_equal "complete", response.parsed_body.dig("checkout", "status")
  end

  # Account deletion marks a paid attempt missing once Stripe no longer
  # holds its session; the app knows no such status.
  test "a missing attempt is complete" do
    paid = attempt(status: "missing")

    ask(plan: "plus", expires_at: paid.expires_at)

    assert_equal "complete", response.parsed_body.dig("checkout", "status")
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "past its expiry by the service's clock, an attempt still open in the row is read from Stripe, writing nothing" do
    late = attempt(expires_at: 1.minute.ago.change(usec: 0), session: "cs_test_late")
    late.update!(public_id: nil) # A waiting sheet from before public ids names the attempt by plan and expiry.
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    before = rows
    { "expired" => "expired", "open" => "open", "complete" => "complete" }.each do |stripe_status, answered|
      WebMock.reset!
      retrieve = stub_stripe(:get, "/checkout/sessions/cs_test_late", checkout_object("cs_test_late", status: stripe_status, subscription: nil))

      ask(plan: "plus", expires_at: late.expires_at)

      assert_response :ok
      assert_equal answered, response.parsed_body.dig("checkout", "status"), "Stripe says #{stripe_status}"
      assert_requested retrieve, times: 1
      assert_not_requested :post, /api\.stripe\.com/
    end
    assert_equal before, rows
    assert_nil Subscription.for(@user)
  end

  test "when Stripe cannot be reached the answer is the service's JSON 502, and nothing changes" do
    late = attempt(expires_at: 1.minute.ago.change(usec: 0), session: "cs_test_late")
    before = rows
    stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/checkout/sessions/cs_test_late}).to_timeout

    ask(plan: "plus", expires_at: late.expires_at)

    assert_response :bad_gateway
    assert_equal({ "error" => "Stripe could not be reached. Try again." }, response.parsed_body)
    assert_equal before, rows
  end

  test "an attempt the service has no row for, or another account's, is answered as none" do
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    theirs = attempt(user: other)
    mine = attempt(plan: "pro", expires_at: 3.hours.from_now.change(usec: 0))

    ask(plan: "plus", expires_at: theirs.expires_at)
    assert_response :ok
    assert_equal({ "checkout" => nil }, response.parsed_body)

    ask(plan: "plus", expires_at: mine.expires_at)
    assert_equal({ "checkout" => nil }, response.parsed_body, "the plan is part of the name")
  end

  test "two attempts sharing a plan and expiry are not told apart: the answer is none, never a guess" do
    at = 1.hour.from_now.change(usec: 0)
    attempt(status: "expired", expires_at: at)
    attempt(status: "open", expires_at: at)

    ask(plan: "plus", expires_at: at)

    assert_response :ok
    assert_equal({ "checkout" => nil }, response.parsed_body)
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "a request that does not name the attempt is refused" do
    [{}, { plan: "plus" }, { expires_at: Time.current.utc.iso8601 }, { plan: "plus", expires_at: "tomorrow" }].each do |params|
      get "/subscription/checkout", params: params, headers: { "Authorization" => "Bearer #{@token}", "Accept" => "application/json" }
      assert_response :unprocessable_entity
      assert_equal({ "error" => "Name the Checkout by its plan and expiry." }, response.parsed_body, params.inspect)
    end
  end

  test "only a native session of the account is accepted" do
    open = attempt
    ask(plan: "plus", expires_at: open.expires_at, token: "not-a-session")
    assert_response :unauthorized
    ask(plan: "plus", expires_at: open.expires_at, token: UserSession.issue(@user, "browser"))
    assert_response :unauthorized
  end
end
