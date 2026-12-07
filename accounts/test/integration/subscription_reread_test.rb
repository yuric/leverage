require "test_helper"

# The subscription read asks Stripe again when a webhook may have been
# missed (P49): an open or unrecorded Checkout, or a payment due. It does
# so at most once per account every 30 seconds, and a Stripe failure
# leaves the stored state as it was. Stripe is stubbed at the HTTP layer.
class SubscriptionRereadTest < ActionDispatch::IntegrationTest
  include StripeStub

  setup do
    @user = User.create!(email_address: "rereader@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
  end

  def auth = { "Authorization" => "Bearer #{@token}", "Accept" => "application/json" }

  def read
    get "/subscription", headers: auth
    assert_response :success
    response.parsed_body.fetch("subscription")
  end

  def bind_customer
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
  end

  def open_attempt
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_test_1",
      stripe_price_id: StripeStub::PRICES.fetch("plus"), public_id: SecureRandom.uuid, expires_at: 23.hours.from_now)
  end

  test "a Checkout paid without its checkout.session.completed reads as active, through the session and the Customer's list" do
    bind_customer
    attempt = open_attempt
    session = stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    list = stub_subscription_list(subscription_object)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)

    shown = read
    assert_equal %w[active plus], shown.values_at("status", "plan")
    assert_requested session, times: 1
    assert_requested list, times: 1
    assert_requested(:get, %r{\A#{Regexp.escape(StripeStub::API)}/subscriptions\?}) do |request|
      query = Rack::Utils.parse_nested_query(request.uri.query)
      query["customer"] == "cus_test_1" && query["status"] == "all"
    end
    assert_equal %w[complete sub_test_1], attempt.reload.values_at(:status, :stripe_subscription_id)
    assert_equal "sub_test_1", Subscription.for(@user).stripe_subscription_id
  end

  test "a payment due whose invoice.paid was missed reads as active once the invoice reads paid" do
    bind_customer
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.utc(2026, 12, 15),
      plan: "plus", status: "past_due", current_period_end: Time.utc(2027, 1, 15), failed_invoice_id: "in_test_1",
      failed_amount_cents: 2000, failed_currency: "usd", first_failed_at: Time.utc(2026, 12, 15), payment_due_by: Time.utc(2026, 12, 29))
    stub_subscription_list(subscription_object)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    invoice = stub_stripe(:get, "/invoices/in_test_1", invoice_object(status: "paid"))

    shown = read
    assert_equal "active", shown.fetch("status")
    assert_nil shown["payment_due"]
    assert_requested invoice, times: 1
    row = Subscription.for(@user)
    assert_equal ["active", nil, nil], [row.status, row.failed_invoice_id, row.payment_due_by]
  end

  test "a second read within 30 seconds asks Stripe nothing, and one after them asks again" do
    bind_customer
    attempt = open_attempt
    session = stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    list = stub_subscription_list

    assert_equal "none", read.fetch("status")
    assert_requested session, times: 1
    assert_requested list, times: 1

    WebMock::RequestRegistry.instance.reset!
    travel 29.seconds do
      assert_equal "none", read.fetch("status")
    end
    assert_not_requested :any, /api\.stripe\.com/

    travel 31.seconds do
      assert_equal "none", read.fetch("status")
    end
    assert_requested session, times: 1
    assert_requested list, times: 1
    assert_equal "open", attempt.reload.status
  end

  test "the limit is kept in the database, so a read in another process is limited too" do
    binding = bind_customer
    open_attempt
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    stub_subscription_list
    binding.update_columns(stripe_reread_at: 10.seconds.ago)

    assert_equal "none", read.fetch("status")
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "a Stripe failure changes nothing and the read still answers the stored state" do
    bind_customer
    attempt = open_attempt
    failure = { error: { type: "api_error", message: "made-up failure" } }
    session = stub_stripe(:get, "/checkout/sessions/cs_test_1", failure, status: 500)
    stub_stripe(:get, "/subscriptions", failure, status: 500)

    assert_equal({ "status" => "none" }, read)
    assert_requested session, at_least_times: 1
    assert_equal "open", attempt.reload.status
    assert_nil Subscription.for(@user)
    assert_equal 0, BillingActivity.count
  end

  test "a Stripe failure while a payment is due keeps the payment due" do
    bind_customer
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.utc(2026, 12, 15),
      plan: "plus", status: "past_due", current_period_end: Time.utc(2027, 1, 15), failed_invoice_id: "in_test_1",
      failed_amount_cents: 2000, failed_currency: "usd", first_failed_at: Time.utc(2026, 12, 15), payment_due_by: Time.utc(2026, 12, 29))
    stub_stripe(:get, "/subscriptions", { error: { type: "api_error", message: "made-up failure" } }, status: 500)

    assert_equal "payment_due", read.fetch("status")
    assert_equal "in_test_1", Subscription.for(@user).failed_invoice_id
  end

  test "an account with no Customer is not read from Stripe, whatever its rows" do
    open_attempt
    CheckoutRequest.create!(id: SecureRandom.uuid, user: @user, livemode: false, plan: "plus", params: { "customer" => "cus_test_1" })

    assert_equal({ "status" => "none" }, read)
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "a settled subscription with nothing pending is not read again" do
    bind_customer
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.utc(2026, 12, 15),
      plan: "plus", status: "active", current_period_end: Time.utc(2027, 1, 15))
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_test_1", status: "complete",
      stripe_subscription_id: "sub_test_1", expires_at: 1.day.ago)

    assert_equal "active", read.fetch("status")
    assert_not_requested :get, %r{\A#{Regexp.escape(StripeStub::API)}/(subscriptions|checkout|invoices)}
  end
end
