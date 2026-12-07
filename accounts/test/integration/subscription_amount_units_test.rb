require "test_helper"

# The units of the amounts the Mac shows (FR-012, FR-017): a declined
# payment names its currency, and a currency's minor units per major unit
# are those Stripe's API amounts use (docs.stripe.com/currencies).
class SubscriptionAmountUnitsTest < ActionDispatch::IntegrationTest
  include StripeStub

  setup do
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
  end

  def state
    get "/subscription", headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :success
    response.parsed_body.fetch("subscription")
  end

  def deliver_event(type, object, stub_path, body, created: Time.current)
    stub_stripe(:get, stub_path, body)
    deliver event_payload(type, object, created: created)
    assert_response :ok
  end

  test "a declined yen invoice reaches GET /subscription with its currency" do
    deliver_event("customer.subscription.updated", { id: "sub_test_1", object: "subscription" },
      "/subscriptions/sub_test_1", subscription_object(status: "past_due"))
    deliver_event("invoice.payment_failed", { id: "in_test_1", object: "invoice" },
      "/invoices/in_test_1", invoice_object(amount_due: 1500).merge(currency: "jpy"),
      created: Time.utc(2027, 1, 15, 9, 0, 0))
    # The payment due has the read ask Stripe again; the invoice is still open.
    stub_subscription_list(subscription_object(status: "past_due"))

    assert_equal({ "status" => "payment_due", "payment_due" => { "plan" => "plus", "invoice_id" => "in_test_1", "amount_cents" => 1500,
      "currency" => "jpy", "declined_on" => "2027-01-15T09:00:00Z", "pay_by" => "2027-01-29T09:00:00Z",
      "period_ends_on" => "2027-01-15T00:00:00Z" } }, state.except("payment_method"))
  end

  test "a payment due recorded without a currency is answered without one" do
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1",
      stripe_created_at: Time.utc(2026, 12, 15), plan: "plus", status: "past_due",
      current_period_end: Time.utc(2027, 1, 15), failed_invoice_id: "in_test_1", failed_amount_cents: 2000,
      first_failed_at: Time.utc(2026, 12, 15, 8, 0, 0), payment_due_by: Time.utc(2026, 12, 29, 8, 0, 0))
    # The payment due has the read ask Stripe again, which lists nothing new.
    stub_subscription_list
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)

    assert_equal({ "plan" => "plus", "invoice_id" => "in_test_1", "amount_cents" => 2000, "declined_on" => "2026-12-15T08:00:00Z",
      "pay_by" => "2026-12-29T08:00:00Z", "period_ends_on" => "2027-01-15T00:00:00Z" }, state.fetch("payment_due"))
  end

  # A plan's amount counts zero-decimal currencies whole, as every release
  # has; Stripe's API carries UGX in hundredths: 5 UGX is 500.
  test "a plan's units are unchanged, and a Stripe amount converts to them" do
    currencies = %w[jpy krw usd huf isk ugx]
    assert_equal({ "jpy" => 1, "krw" => 1, "usd" => 100, "huf" => 100, "isk" => 100, "ugx" => 1 },
      currencies.index_with { |currency| Plan.minor_units_per_major(currency) })
    assert_equal({ "jpy" => 1, "krw" => 1, "usd" => 100, "huf" => 100, "isk" => 100, "ugx" => 100 },
      currencies.index_with { |currency| Plan.stripe_units_per_major(currency) })
    assert_equal [5000, 1500, 2000, nil], [Plan.amount_from_stripe(500_000, "ugx"), Plan.amount_from_stripe(1500, "jpy"),
      Plan.amount_from_stripe(2000, "usd"), Plan.amount_from_stripe(500_050, "ugx")]
    assert_equal "1234.56 HUF", Plan.amount_text(123_456, "huf")
  end

  test "a shilling plan entered by hand reads as every release has shown it" do
    plan = Plan.create!(key: "shilling", name: "Shilling", amount_cents: 5000, currency: "ugx", interval: "month",
      includes: ["Everything in Leverage"], support: "Email", position: 9, offered: false)

    get "/subscription/plans"
    assert_response :success
    shilling = response.parsed_body.fetch("plans").find { |entry| entry["key"] == "shilling" }
    assert_equal [5000, "ugx", 1], shilling.values_at("amount_cents", "currency", "minor_units_per_major")
    assert_equal "5000 UGX a month", plan.price_text
  end
end
