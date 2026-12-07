require "test_helper"

# Billing calls that reach Stripe are limited per account, so one owner's
# loop cannot spend the service's Stripe allowance. Reads the app repeats
# have allowances of their own: the receipts, and the state and an open
# Checkout, which count only when they would reach Stripe.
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

  # Uses up the allowance of Checkout, the portal and changes with a call
  # that is counted and then refused before Stripe.
  def spend_stripe_allowance
    SubscriptionsController::STRIPE_LIMIT.times do
      json_post "/subscription/plan", { plan: "no-such-plan" }
      assert_response :unprocessable_entity
    end
  end

  def refusals(log) = log.lines.grep(/rate limit/).map(&:strip)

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
    120.times do
      get "/subscription/receipts", headers: auth
      assert_response :ok
    end
    travel 10.minutes
    log = capture_log { get "/subscription/receipts", headers: auth }
    assert_response :too_many_requests
    assert_equal "300", response.headers["Retry-After"]
    assert_requested @invoices, times: 120
    assert_equal ["Billing request refused by its rate limit (billing/stripe-receipts)"], refusals(log)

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
    spend_stripe_allowance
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

  # The app reads the receipts again each time the subscription answers.
  test "reading the receipts leaves the allowance of Checkout, the portal and changes" do
    attempt = CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", public_id: SecureRandom.uuid, stripe_session_id: "cs_test_open",
      expires_at: 1.day.from_now)
    session = checkout_object("cs_test_open", plan: "pro").merge(metadata: { plan: "pro", leverage_checkout_request: attempt.public_id })
    stub_stripe(:get, "/checkout/sessions/cs_test_open", session)
    expire = stub_stripe(:post, "/checkout/sessions/cs_test_open/expire", session.merge(status: "expired"))
    61.times do
      get "/subscription/receipts", headers: auth
      assert_response :ok
    end

    delete "/subscription/checkout/#{attempt.public_id}", headers: auth
    assert_response :ok
    assert_equal "expired", response.parsed_body.dig("checkout", "status")
    assert_requested expire, times: 1
  end

  test "the deletion page's portal counts against the same allowance" do
    travel_to Time.utc(2026, 12, 7, 12, 0, 0)
    subscribe
    stub_stripe(:get, "/subscriptions", { object: "list", data: [subscription_object], has_more: false })
    portal = stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", object: "billing_portal.session",
      url: "https://billing.stripe.com/p/session/test_limits" })
    submit_form "/session/new", "/session", session: { email_address: @user.email_address, password: "example secure passphrase" }
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: "example secure passphrase", confirmation: "delete" }
    assert_response :conflict
    form = Nokogiri::HTML(response.body).css("form").find { |f| f["action"] == "/account_deletion/portal" }
    token = form.at_css('input[name="authenticity_token"]')["value"]

    post "/account_deletion/portal", params: { authenticity_token: token }
    assert_response :success
    assert_requested portal, times: 1
    # Calls the app makes use up the rest of the same allowance.
    SubscriptionsController::STRIPE_LIMIT.times { json_post "/subscription/plan", { plan: "no-such-plan" } }

    travel 10.minutes
    log = capture_log { post "/account_deletion/portal", params: { authenticity_token: token } }
    assert_response :too_many_requests
    assert_equal "300", response.headers["Retry-After"]
    assert_equal ["Billing request refused by its rate limit (billing/stripe)"], refusals(log)
    assert_requested portal, times: 1
    json_post "/subscription/portal"
    assert_response :too_many_requests
  end

  test "a deletion whose password is right counts against the same allowance before Stripe is asked" do
    subscribe
    list = stub_stripe(:get, "/subscriptions", { object: "list", data: [], has_more: false })
    spend_stripe_allowance
    forget_stripe_requests

    log = capture_log do
      post "/account_deletion", params: { account_deletion: { password: "example secure passphrase", confirmation: "delete" } }, as: :json,
        headers: auth
    end
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?
    assert_equal ["Billing request refused by its rate limit (billing/stripe)"], refusals(log)
    assert_not_requested :any, /api\.stripe\.com/
    assert_not_requested list
    assert User.exists?(@user.id)

    # A wrong password is refused as before, and is not a billing request.
    post "/account_deletion", params: { account_deletion: { password: "not the passphrase at all", confirmation: "delete" } }, as: :json,
      headers: auth
    assert_response :forbidden
  end

  test "a review reports the time left and is logged like the other refusals" do
    travel_to Time.utc(2026, 12, 7, 12, 0, 0)
    subscribe
    SubscriptionsController::REVIEW_LIMIT.times { RequestLimit.allowed?("subscription-review", @user.id, SubscriptionsController::REVIEW_LIMIT) }
    travel 10.minutes
    log = capture_log { json_post "/subscription/review", { operation: "cancel" } }
    assert_response :too_many_requests
    assert_equal "300", response.headers["Retry-After"]
    assert_equal ["Billing request refused by its rate limit (subscription-review)"], refusals(log)
    assert_not_requested :any, /api\.stripe\.com/
  end

  # A subscription whose period ended is read from Stripe again, on every
  # state read for as long as Stripe's answer does not move it on.
  test "a state read that refreshes an ended period is counted before Stripe is asked" do
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "past_due", started_at: 2.months.ago, current_period_end: 1.minute.ago)
    refresh = stub_stripe(:get, "/subscriptions/sub_test_1", { error: { type: "rate_limit_error", message: "made-up refusal" } }, status: 429)
    120.times do
      get "/subscription", headers: auth
      assert_response :ok
    end
    assert_requested refresh, times: 120

    log = capture_log { get "/subscription", headers: auth }
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?
    assert_equal ["Billing request refused by its rate limit (billing/stripe-read)"], refusals(log)
    assert_requested refresh, times: 120
  end

  # The missed-webhook reread (Billing::Reread) bounds itself to once every
  # 30 seconds and is not counted against READ_LIMIT, so an owner whose
  # Checkout was paid without its webhook still reads it at the limit.
  test "the missed-webhook reread is not counted against the read limit" do
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_test_reread",
      stripe_price_id: StripeStub::PRICES.fetch("plus"), public_id: SecureRandom.uuid, expires_at: 23.hours.from_now)
    retrieve = stub_stripe(:get, "/checkout/sessions/cs_test_reread", checkout_object("cs_test_reread"))
    list = stub_stripe(:get, "/subscriptions", { object: "list", data: [], has_more: false })
    SubscriptionsController::READ_LIMIT.times { RequestLimit.allowed?("billing/stripe-read", @user.id, SubscriptionsController::READ_LIMIT) }

    get "/subscription", headers: auth
    assert_response :ok
    assert_requested retrieve, times: 1
    assert_requested list, times: 1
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
    json_post "/subscription/plan", { plan: "no-such-plan" }
    assert_response :unprocessable_entity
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
