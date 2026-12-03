require "test_helper"
require_relative "../support/admin_browser"

# No key-shaped string, Stripe page URL, bearer or event body reaches the
# logs or the service's rows (FR-016, FR-021, ADR 0023).
class SubscriptionSecretsTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  KEY_SHAPED = /\b(?:sk|rk|pk)_(?:test|live)_[A-Za-z0-9]{8,}|\bwhsec_[A-Za-z0-9]{8,}/
  CHECKOUT_URL = "https://checkout.stripe.com/c/pay/cs_test_1".freeze
  BILLING_TABLES = [StripeCustomer, Subscription, CheckoutAttempt, StripeEvent, BillingActivity, SubscriptionReview,
    SubscriptionRevocation, RestoredSubscriptionPrice].freeze
  PORTAL_URL = "https://billing.stripe.com/p/session/test_secret_1".freeze

  setup do
    @log = StringIO.new
    @capture = ActiveSupport::Logger.new(@log).tap { |logger| logger.level = :debug }
    Rails.logger.broadcast_to(@capture)
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
  end

  teardown do
    Rails.logger.stop_broadcasting_to(@capture)
  end

  test "keys, page URLs, the bearer and event bodies are neither logged nor stored" do
    headers = { "Authorization" => "Bearer #{@token}", "Content-Type" => "application/json", "Accept" => "application/json" }
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", checkout_object("cs_test_1"))
    post "/subscription/checkout", params: JSON.generate(plan: "plus"), headers: headers
    assert_response :created

    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    body_marker = "event-body-marker-#{SecureRandom.hex(8)}"
    object = { id: "cs_test_1", object: "checkout.session", url: CHECKOUT_URL, metadata: { note: body_marker } }
    deliver event_payload("checkout.session.completed", object)
    assert_response :ok

    stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", object: "billing_portal.session", url: PORTAL_URL })
    post "/subscription/portal", params: JSON.generate(flow: "payment_method_update"), headers: headers
    assert_response :created
    get "/subscription", headers: headers
    assert_response :success

    logged = @log.string
    assert_operator logged.length, :>, 0, "expected request logs to be captured"
    stored = BILLING_TABLES.flat_map { |model| model.all.map(&:attributes) }.to_json
    { "logs" => logged, "rows" => stored }.each do |where, text|
      assert_no_match KEY_SHAPED, text, "a key-shaped string is in the #{where}"
      [StripeStub.secret_key, StripeStub.webhook_secret, CHECKOUT_URL, PORTAL_URL, @token, body_marker].each do |secret|
        refute_includes text, secret, "a secret value is in the #{where}"
      end
    end
  end

  test "the browser's signed revocation confirmation and native review token stay out of request logs" do
    StripeCustomer.create!(user: @user, customer_id: "cus_test_1", livemode: false)
    remote = subscription_object(period_end: 1.month.from_now)
    remote[:items][:data].first[:price].merge!(currency: "usd", unit_amount: 2000, recurring: { interval: "month", interval_count: 1 })
    Billing::Sync.apply!(Stripe::Subscription.construct_from(remote))
    stub_stripe(:get, "/subscriptions/sub_test_1", remote)
    headers = { "Authorization" => "Bearer #{@token}" }
    post "/subscription/review", params: { operation: "cancel" }, headers: headers, as: :json
    assert_response :success
    review_token = response.parsed_body.fetch("review").fetch("token")
    # A row id is visible to database operators and appears in the Stripe
    # idempotency key. Only the signed form can authorize the change.
    post "/subscription/confirm", params: { token: SubscriptionReview.sole.id }, headers: headers, as: :json
    assert_response :conflict
    assert_not_requested :post, "#{StripeStub::API}/subscriptions/sub_test_1"

    # Retry an already settled, signed instruction. Its stored quote and
    # signed form contain the original charge and the masked destination.
    admin = account("operator@example.test", role: "admin")
    sign_in(admin)
    browser_session = UserSession.find_by!(user: admin, kind: "browser")
    quote = { "subscription_id" => "sub_previous", "charge_id" => "ch_private_123",
      "customer_id" => "cus_test_1", "destination" => "Visa ending 9638" }
    finished = SubscriptionRevocation.create!(user: @user, actor_id: admin.id, livemode: false, customer_id: "cus_test_1",
      subscription_id: "sub_previous", quote: quote, status: "succeeded", reviewed_at: 5.minutes.ago, cleared_at: Time.current)
    fields = { "session" => browser_session.id, "user" => @user.id, "env" => false, "quote" => quote,
      "at" => Time.current.to_i, "nonce" => finished.id }
    confirmation = SubscriptionRevocation.verifier.generate(fields, purpose: :revoke, expires_in: 15.minutes)
    admin_post "/admin/users/#{@user.id}/subscription_revocation", confirmation: confirmation
    assert_response :redirect
    stored = BILLING_TABLES.flat_map { |model| model.all.map(&:attributes) }.to_json
    [confirmation, review_token, StripeStub.secret_key, StripeStub.webhook_secret, @token].each do |value|
      refute stored.include?(value), "a billing credential reached a stored row"
    end

    stub_stripe(:post, "/subscriptions/sub_test_1", remote.merge(cancel_at_period_end: true))
    post "/subscription/confirm", params: { token: review_token }, headers: headers, as: :json
    assert_response :success
    assert_empty SubscriptionReview.all
    assert_match(/confirmation.{0,8}\[FILTERED\]/, @log.string)
    assert_match(/token.{0,8}\[FILTERED\]/, @log.string)
    [confirmation, review_token, quote.fetch("charge_id"), quote.fetch("destination"), StripeStub.secret_key, StripeStub.webhook_secret, @token].each do |value|
      refute @log.string.include?(value), "a billing credential reached the log"
    end
  end
end
