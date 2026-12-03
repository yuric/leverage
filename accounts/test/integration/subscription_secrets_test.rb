require "test_helper"

# No key-shaped string, Stripe page URL, bearer or event body reaches the
# logs or the service's rows (FR-016, FR-021, ADR 0023).
class SubscriptionSecretsTest < ActionDispatch::IntegrationTest
  include StripeStub

  KEY_SHAPED = /\b(?:sk|rk|pk)_(?:test|live)_[A-Za-z0-9]{8,}|\bwhsec_[A-Za-z0-9]{8,}/
  CHECKOUT_URL = "https://checkout.stripe.com/c/pay/cs_test_1".freeze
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
    stored = [StripeCustomer, Subscription, CheckoutAttempt, StripeEvent, BillingActivity].flat_map { |model| model.all.map(&:attributes) }.to_json
    { "logs" => logged, "rows" => stored }.each do |where, text|
      assert_no_match KEY_SHAPED, text, "a key-shaped string is in the #{where}"
      [StripeStub.secret_key, StripeStub.webhook_secret, CHECKOUT_URL, PORTAL_URL, @token, body_marker].each do |secret|
        refute_includes text, secret, "a secret value is in the #{where}"
      end
    end
  end
end
