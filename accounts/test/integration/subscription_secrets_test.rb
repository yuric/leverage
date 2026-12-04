require "test_helper"

# No key-shaped string, card number, security code, Stripe page URL, bearer
# or event body reaches the logs, the service's rows or a response body
# (FR-016, FR-021, ADR 0023).
class SubscriptionSecretsTest < ActionDispatch::IntegrationTest
  include StripeStub

  KEY_SHAPED = /\b(?:sk|rk|pk)_(?:test|live)_[A-Za-z0-9]{8,}|\bwhsec_[A-Za-z0-9]{8,}/
  # Thirteen to nineteen digits, with single spaces or hyphens between them;
  # a candidate is a card number only when it passes the Luhn check.
  PAN_CANDIDATE = /(?<![\w.])\d(?:[ -]?\d){12,18}(?![\w.])/
  # A security code named as one (Stripe's `cvc`, `cvv`, `security_code`) with its digits.
  CVC_SHAPED = /\b(?:cvc|cvv|csc|cid|security[_ -]?code)\b["']?\s*(?:[:=]|=>)\s*["']?\d{3,4}\b/i
  TEST_CARD = "4242424242424242".freeze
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

  def luhn?(digits)
    sum = digits.reverse.each_char.each_with_index.sum do |char, index|
      digit = char.to_i
      digit *= 2 if index.odd?
      digit > 9 ? digit - 9 : digit
    end
    (sum % 10).zero?
  end

  def card_numbers_in(text)
    text.scan(PAN_CANDIDATE).map { |candidate| candidate.delete(" -") }.select { |digits| luhn?(digits) }
  end

  test "the card scan finds Stripe's test card, spaced or not, and a code named as one, and passes ids and amounts" do
    assert_equal [TEST_CARD], card_numbers_in("number #{TEST_CARD} end")
    assert_equal [TEST_CARD], card_numbers_in("4242 4242 4242 4242")
    assert_equal [TEST_CARD], card_numbers_in("{\"number\":\"4242-4242-4242-4242\"}")
    assert_empty card_numbers_in("4242424242424241 cs_test_1 12345678")
    assert_match CVC_SHAPED, %({"cvc":"314"})
    assert_match CVC_SHAPED, "security_code: 1234"
    assert_no_match CVC_SHAPED, %({"cvc_check":"pass"})
  end

  test "keys, page URLs, the bearer and event bodies are neither logged nor stored" do
    headers = { "Authorization" => "Bearer #{@token}", "Content-Type" => "application/json", "Accept" => "application/json" }
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", checkout_object("cs_test_1"))
    post "/subscription/checkout", params: JSON.generate(plan: "plus"), headers: headers
    assert_response :created
    bodies = [response.body]

    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    body_marker = "event-body-marker-#{SecureRandom.hex(8)}"
    object = { id: "cs_test_1", object: "checkout.session", url: CHECKOUT_URL,
               metadata: { note: body_marker, number: TEST_CARD, cvc: "314" } }
    deliver event_payload("checkout.session.completed", object)
    assert_response :ok
    bodies << response.body

    stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", object: "billing_portal.session", url: PORTAL_URL })
    post "/subscription/portal", params: JSON.generate(flow: "payment_method_update"), headers: headers
    assert_response :created
    bodies << response.body
    get "/subscription", headers: headers
    assert_response :success
    bodies << response.body
    get "/subscription/plans", headers: headers
    assert_response :success
    bodies << response.body

    logged = @log.string
    assert_operator logged.length, :>, 0, "expected request logs to be captured"
    stored = [StripeCustomer, Subscription, CheckoutAttempt, StripeEvent].flat_map { |model| model.all.map(&:attributes) }.to_json
    # The checkout and portal responses carry their Stripe page URLs by
    # design (the owner's browser opens them), so the URLs are barred only
    # from the logs and rows.
    { "logs" => [logged, true], "rows" => [stored, true], "response bodies" => [bodies.join("\n"), false] }.each do |where, (text, urls_barred)|
      assert_no_match KEY_SHAPED, text, "a key-shaped string is in the #{where}"
      assert_empty card_numbers_in(text), "a card number is in the #{where}"
      assert_no_match CVC_SHAPED, text, "a security code is in the #{where}"
      secrets = [StripeStub.secret_key, StripeStub.webhook_secret, @token, body_marker, TEST_CARD]
      secrets += [CHECKOUT_URL, PORTAL_URL] if urls_barred
      secrets.each { |secret| refute_includes text, secret, "a secret value is in the #{where}" }
    end
  end
end
