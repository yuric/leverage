require "test_helper"

# Billing calls that reach Stripe are limited per account, so one owner's
# loop cannot spend the service's Stripe allowance. Reads the app repeats
# (the state on every activation, an open Checkout every 3 seconds) count
# only when they would reach Stripe.
class BillingRequestLimitsTest < ActionDispatch::IntegrationTest
  include StripeStub

  PREVIEW = "#{StripeStub::API}/invoices/create_preview".freeze

  setup do
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    @invoices = stub_stripe(:get, "/invoices", { object: "list", data: [], has_more: false })
  end

  def auth(token = @token)
    { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def json_post(path, body = {}, token: @token)
    post path, params: JSON.generate(body), headers: auth(token).merge("Content-Type" => "application/json")
  end

  def detailed = auth.merge("X-Leverage-Billing-Review" => "1")

  def subscribe
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", started_at: 1.month.ago, current_period_end: 1.month.from_now)
  end

  def forget_stripe_requests = WebMock::RequestRegistry.instance.reset!

  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io, level: :info)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  test "receipts are refused once the account used its allowance, before Stripe is asked" do
    travel_to Time.utc(2026, 12, 7, 12, 0, 0)
    60.times do
      get "/subscription/receipts", headers: auth
      assert_response :ok
    end
    travel 10.minutes
    log = capture_log { get "/subscription/receipts", headers: auth }
    assert_response :too_many_requests
    assert_equal "300", response.headers["Retry-After"]
    assert_requested @invoices, times: 60
    assert_equal ["Billing request refused by its rate limit (billing/stripe)"], log.lines.grep(/rate limit/).map(&:strip)

    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    get "/subscription/receipts", headers: auth(UserSession.issue(other, "native"))
    assert_response :ok

    travel RequestLimit::WINDOW + 1.second do
      get "/subscription/receipts", headers: auth
      assert_response :ok
    end
  end

  test "every billing call that reaches Stripe shares the allowance" do
    subscribe
    attempt = CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", public_id: SecureRandom.uuid, stripe_session_id: "cs_test_open",
      expires_at: 1.day.from_now)
    60.times { get "/subscription/receipts", headers: auth }
    forget_stripe_requests

    json_post "/subscription/portal"
    assert_response :too_many_requests
    json_post "/subscription/portal", { flow: "payment_method_update" }
    assert_response :too_many_requests
    json_post "/subscription/checkout", { plan: "pro" }
    assert_response :too_many_requests
    delete "/subscription/checkout/#{attempt.public_id}", headers: auth
    assert_response :too_many_requests
    delete "/subscription/checkout", headers: auth
    assert_response :too_many_requests
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :too_many_requests
    json_post "/subscription/cancel"
    assert_response :too_many_requests
    json_post "/subscription/confirm", { token: "any" }
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?
    assert_not_requested :any, /api\.stripe\.com/
    assert_equal "open", attempt.reload.status
  end

  test "a billing call added later is limited unless it is metered elsewhere" do
    SubscriptionsController.define_method(:probe) { render json: {} }
    with_routing do |routes|
      routes.draw { get "/subscription/probe", to: "subscriptions#probe" }
      60.times do
        get "/subscription/probe", headers: auth
        assert_response :ok
      end
      get "/subscription/probe", headers: auth
      assert_response :too_many_requests
    end
  ensure
    SubscriptionsController.send(:remove_method, :probe)
  end

  test "a state read is limited only when it reaches Stripe" do
    130.times do
      get "/subscription", headers: detailed
      assert_response :ok
    end
    assert_not_requested :any, /api\.stripe\.com/

    subscribe
    120.times do
      get "/subscription", headers: detailed
      assert_response :ok
    end
    get "/subscription", headers: detailed
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?
    get "/subscription", headers: auth
    assert_response :too_many_requests
    assert_requested :post, PREVIEW, times: 120

    # The state reads have an allowance of their own.
    get "/subscription/receipts", headers: auth
    assert_response :ok
  end

  test "polling an open Checkout is limited only when it reaches Stripe" do
    attempt = CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", public_id: SecureRandom.uuid, stripe_session_id: "cs_test_poll",
      expires_at: 1.hour.from_now)
    130.times do
      get "/subscription/checkout", params: { attempt: attempt.public_id }, headers: auth
      assert_response :ok
      assert_equal "open", response.parsed_body.dig("checkout", "status")
    end
    assert_not_requested :any, /api\.stripe\.com/

    attempt.update!(expires_at: 1.minute.ago)
    retrieve = stub_stripe(:get, "/checkout/sessions/cs_test_poll", checkout_object("cs_test_poll", plan: "pro"))
    120.times { get "/subscription/checkout", params: { attempt: attempt.public_id }, headers: auth }
    get "/subscription/checkout", params: { attempt: attempt.public_id }, headers: auth
    assert_response :too_many_requests
    assert_requested retrieve, times: 120
  end
end
