require "test_helper"
require_relative "../support/admin_browser"

# No key-shaped string, card number, security code, Stripe page URL, bearer
# or event body reaches the logs, the service's rows or a response body
# (FR-016, FR-021, ADR 0023).
class SubscriptionSecretsTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  KEY_SHAPED = /\b(?:sk|rk|pk)_(?:test|live)_[A-Za-z0-9]{8,}|\bwhsec_[A-Za-z0-9]{8,}/
  # A run of 13 to 19 digits, single spaces or hyphens between them, not part
  # of a longer word, decimal or hyphenated id.
  PAN_CANDIDATE = /(?<![\w.-])\d(?:[ -]?\d){12,18}(?![\w-]|\.\d)/
  # Issuer prefix and length: Visa 4 (13, 16, 19), Mastercard 51-55 and
  # 2221-2720 (16), Amex 34 and 37 (15), Discover 6011 and 65 (16).
  ISSUER_FORMAT = /\A(?:4(?:\d{12}|\d{15}|\d{18})|5[1-5]\d{14}|(?:222[1-9]|22[3-9]\d|2[3-6]\d\d|27[01]\d|2720)\d{12}|3[47]\d{13}|(?:6011|65\d\d)\d{12})\z/
  # A security code named as one (Stripe's `cvc`, `cvv`, `security_code`) with its digits.
  CVC_SHAPED = /\b(?:cvc|cvv|csc|cid|security[_ -]?code)\b["']?\s*(?:[:=]|=>)\s*["']?\d{3,4}\b/i
  TEST_CARD = "4242424242424242".freeze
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

  def luhn?(digits)
    sum = digits.reverse.each_char.each_with_index.sum do |char, index|
      digit = char.to_i
      digit *= 2 if index.odd?
      digit > 9 ? digit - 9 : digit
    end
    (sum % 10).zero?
  end

  def card_numbers_in(text)
    text.scan(PAN_CANDIDATE).map { |candidate| candidate.delete(" -") }.select { |digits| ISSUER_FORMAT.match?(digits) && luhn?(digits) }
  end

  test "the card scan finds the test cards of every issuer, spaced or hyphenated, and a code named as one" do
    cards = %w[4242424242424242 4000056655665556 5555555555554444 2223003122003222 378282246310005 371449635398431
               6011111111111117 6500000000000002 4222222222222]
    cards.each do |card|
      assert luhn?(card), card
      assert_equal [card], card_numbers_in("number #{card} end"), card
      assert_equal [card], card_numbers_in(%({"number":"#{card}"})), card
    end
    assert_equal [TEST_CARD], card_numbers_in("4242 4242 4242 4242")
    assert_equal [TEST_CARD], card_numbers_in("{\"number\":\"4242-4242-4242-4242\"}")
    assert_equal ["378282246310005"], card_numbers_in("3782 822463 10005")
    assert_equal [TEST_CARD], card_numbers_in("paid with #{TEST_CARD}.")
    assert_empty card_numbers_in("4242424242424241 cs_test_1 12345678"), "not Luhn-valid"
    assert_empty card_numbers_in("1234567812345670"), "no issuer prefix"
    assert_empty card_numbers_in("x4242424242424242 4242424242424242x 4242424242424242.5 42424242424242421"), "bounded"
    assert_match CVC_SHAPED, %({"cvc":"314"})
    assert_match CVC_SHAPED, "security_code: 1234"
    assert_no_match CVC_SHAPED, %({"cvc_check":"pass"})
  end

  # The service logs epoch times, request ids, Stripe object ids, amounts and
  # row ids. The generator uses a fixed seed, so a failure repeats. Epoch
  # microseconds are 16 digits; they begin with 1 until 2033 and with 2 until
  # 2.221e15 (mid 2040, where they would meet Mastercard's 2221 prefix), so
  # the times here run from 2000 to 2039.
  test "the card scan matches nothing in generated epoch times, ids, amounts and row ids" do
    random = Random.new(20_261_203)
    first_ms = Time.utc(2000).to_i * 1000
    last_ms = Time.utc(2040).to_i * 1000 - 1
    alphabet = [*"a".."z", *"A".."Z", *"0".."9"]
    shapes = {
      "epoch ms" => -> { random.rand(first_ms..last_ms).to_s },
      "epoch us" => -> { (random.rand(first_ms..last_ms) * 1000 + random.rand(1000)).to_s },
      "epoch ns" => -> { (random.rand(first_ms..last_ms) * 1_000_000 + random.rand(1_000_000)).to_s },
      "request id" => -> { hex = random.bytes(16).unpack1("H*"); random.rand(2).zero? ? hex : hex.unpack("a8a4a4a4a12").join("-") },
      "stripe id" => -> { %w[cs_test_ evt_ cus_ sub_ in_ bps_ pi_].sample(random: random) + Array.new(random.rand(8..24)) { alphabet.sample(random: random) }.join },
      "amount" => -> { [random.rand(1..99_999_999).to_s, format("%.2f", random.rand * 1000), "$#{random.rand(1..9999)}.00"].sample(random: random) },
      "row id" => -> { random.rand(1..999_999_999_999).to_s }
    }
    templates = ['"created":%s', "id=%s ", "at %s.", "%s", "(%s)", "request %s done", "[%s] GET /subscription", "created_at: %s"]
    checked = 0
    shapes.each do |name, make|
      600.times do
        value = make.call
        text = format(templates.sample(random: random), value)
        assert_empty card_numbers_in(text), "#{name}: #{text}"
        checked += 1
      end
    end
    assert_equal 4200, checked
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
    stored = BILLING_TABLES.flat_map { |model| model.all.map(&:attributes) }.to_json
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
