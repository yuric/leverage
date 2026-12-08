require "test_helper"

# Managing a subscription from the app (ADR 0023, FR-012 to FR-015): the
# next payment's amount, the receipts, changing the plan and cancelling at
# the end of the paid period, with Stripe stubbed at the HTTP layer.
class SubscriptionManagementTest < ActionDispatch::IntegrationTest
  include StripeStub

  SUBSCRIPTION = "#{StripeStub::API}/subscriptions/sub_test_1".freeze
  INVOICES = "#{StripeStub::API}/invoices".freeze
  PREVIEW = "#{StripeStub::API}/invoices/create_preview".freeze
  # The payment method expansions, as Stripe's form encoding indexes them.
  EXPAND_FORM = { "0" => "default_payment_method", "1" => "customer.invoice_settings.default_payment_method" }.freeze

  setup do
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
    # A state read while a payment is due also asks Stripe again
    # (Billing::Reread); it lists nothing beyond the recorded row here.
    stub_subscription_list
  end

  def auth(token = @token)
    { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def json_post(path, body = {}, token: @token)
    post path, params: JSON.generate(body), headers: auth(token).merge("Content-Type" => "application/json")
  end

  def bind_customer
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
  end

  def subscribe(**attributes)
    bind_customer
    Subscription.create!({ user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", current_period_end: Time.utc(2027, 1, 15), payment_method_kind: "card",
      card_brand: "visa", card_last4: "4242", card_exp_month: 12, card_exp_year: 2030 }.merge(attributes))
  end

  def state
    get "/subscription", headers: auth
    assert_response :success
    response.parsed_body.fetch("subscription")
  end

  # -- The next payment (FR-012) --

  test "an active subscription's state carries the next invoice's amount, tax included" do
    subscribe
    stub_stripe(:post, "/invoices/create_preview", preview_object(amount_due: 2163))

    assert_equal({ "amount_cents" => 2163, "currency" => "usd" }, state.fetch("next_payment"))
    assert_requested(:post, PREVIEW) do |request|
      stripe_form(request) == { "customer" => "cus_test_1", "subscription" => "sub_test_1" }
    end
  end

  test "the state read leaves the next payment out when Stripe cannot preview it, and still answers" do
    subscribe
    assert_equal({ "status" => "active", "plan" => "plus", "renews_on" => "2027-01-15T00:00:00Z" }, state.except("payment_method"))

    stub_request(:post, PREVIEW).to_timeout
    assert_equal "active", state.fetch("status")
    assert_not state.key?("next_payment")
  end

  test "only an active subscription asks for the next payment, and not with billing off" do
    subscribe(cancel_at_period_end: true)
    assert_equal "cancelled", state.fetch("status")
    Subscription.sole.update!(cancel_at_period_end: false, failed_invoice_id: "in_test_1", failed_amount_cents: 2000,
      first_failed_at: Time.utc(2026, 12, 15), payment_due_by: Time.utc(2026, 12, 29))
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)
    assert_equal "payment_due", state.fetch("status")
    assert_not_requested :post, PREVIEW

    Subscription.sole.update!(failed_invoice_id: nil, failed_amount_cents: nil, first_failed_at: nil, payment_due_by: nil)
    ENV.delete("STRIPE_SECRET_KEY")
    assert_equal "active", state.fetch("status")
    assert_not_requested :post, PREVIEW
  end

  test "a payment due carries the end of the paid period" do
    subscribe(status: "past_due", failed_invoice_id: "in_test_1", failed_amount_cents: 2000,
      failed_currency: "usd", first_failed_at: Time.utc(2026, 12, 15, 8, 0, 0), payment_due_by: Time.utc(2026, 12, 29, 8, 0, 0))
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)
    assert_equal({ "plan" => "plus", "invoice_id" => "in_test_1", "amount_cents" => 2000, "currency" => "usd",
      "declined_on" => "2026-12-15T08:00:00Z", "pay_by" => "2026-12-29T08:00:00Z", "period_ends_on" => "2027-01-15T00:00:00Z" }, state.fetch("payment_due"))
  end

  # -- Receipts (FR-012, FR-013) --

  test "receipts list the owner's paid invoices, newest first, with date, amount, plan and Stripe's pages" do
    bind_customer
    stub_stripe(:get, "/invoices", { object: "list", has_more: false, url: "/v1/invoices", data: [
      paid_invoice("in_test_3", plan: "pro", paid_at: Time.utc(2027, 2, 15), amount_paid: 10_000, proration_price: StripeStub::PRICES["plus"]),
      paid_invoice("in_test_2", plan: "plus", paid_at: Time.utc(2027, 1, 15), amount_paid: 2163),
      paid_invoice("in_test_1", plan: nil, paid_at: Time.utc(2026, 12, 15)),
      paid_invoice("in_test_0", paid_at: Time.utc(2026, 11, 15), hosted: false)
    ] })

    get "/subscription/receipts", headers: auth
    assert_response :success
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal [
      { "id" => "in_test_3", "paid_on" => "2027-02-15T00:00:00Z", "amount_cents" => 10_000, "currency" => "usd", "plan" => "pro",
        "url" => "https://invoice.stripe.com/i/acct_test/in_test_3", "pdf_url" => "https://pay.stripe.com/invoice/acct_test/in_test_3/pdf" },
      { "id" => "in_test_2", "paid_on" => "2027-01-15T00:00:00Z", "amount_cents" => 2163, "currency" => "usd", "plan" => "plus",
        "url" => "https://invoice.stripe.com/i/acct_test/in_test_2", "pdf_url" => "https://pay.stripe.com/invoice/acct_test/in_test_2/pdf" },
      { "id" => "in_test_1", "paid_on" => "2026-12-15T00:00:00Z", "amount_cents" => 2000, "currency" => "usd", "plan" => nil,
        "url" => "https://invoice.stripe.com/i/acct_test/in_test_1", "pdf_url" => "https://pay.stripe.com/invoice/acct_test/in_test_1/pdf" }
    ], response.parsed_body.fetch("receipts")
    assert_requested(:get, INVOICES, query: { "customer" => "cus_test_1", "status" => "paid", "limit" => "24" })
  end

  test "a receipt at a plan's former Price names that plan" do
    bind_customer
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")
    stub_stripe(:get, "/invoices", { object: "list", has_more: false, url: "/v1/invoices", data: [
      paid_invoice("in_test_2", plan: "price_test_plus_2"), paid_invoice("in_test_1", plan: "plus")
    ] })
    get "/subscription/receipts", headers: auth
    assert_response :success
    assert_equal %w[plus plus], response.parsed_body.fetch("receipts").map { |receipt| receipt["plan"] }
  end

  test "a receipt in a zero-decimal currency keeps Stripe's amount and names the currency" do
    bind_customer
    stub_stripe(:get, "/invoices", { object: "list", has_more: false, url: "/v1/invoices", data: [
      paid_invoice("in_test_1", amount_paid: 1500).merge(currency: "jpy")
    ] })
    get "/subscription/receipts", headers: auth
    assert_response :success
    assert_equal [[1500, "jpy"]], response.parsed_body.fetch("receipts").map { |receipt| receipt.values_at("amount_cents", "currency") }
  end

  test "receipts are empty before a Stripe Customer exists, and another owner's are never listed" do
    get "/subscription/receipts", headers: auth
    assert_response :success
    assert_equal({ "receipts" => [] }, response.parsed_body)

    bind_customer
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    get "/subscription/receipts", headers: auth(UserSession.issue(other, "native"))
    assert_equal({ "receipts" => [] }, response.parsed_body)
    assert_not_requested :any, /api\.stripe\.com/
  end

  # -- Change plan (FR-014) --

  # An upgrade is charged at once (ADR 0053): see subscription_upgrade_test.rb.
  test "change plan to a cheaper plan replaces the subscription's price with Stripe's default proration and answers the new state" do
    subscribe(plan: "pro")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))
    stub_stripe(:post, "/subscriptions/sub_test_1", subscription_object(plan: "plus"))

    json_post "/subscription/plan", { plan: "plus" }
    assert_response :success
    assert_equal({ "status" => "active", "plan" => "plus", "renews_on" => "2027-01-15T00:00:00Z",
      "payment_method" => { "kind" => "card", "brand" => "visa", "last4" => "4242", "exp_month" => 12, "exp_year" => 2030 } },
      response.parsed_body.fetch("subscription"))
    assert_equal "plus", Subscription.sole.plan

    assert_requested(:post, SUBSCRIPTION, times: 1) do |request|
      form = stripe_form(request)
      request.headers["Idempotency-Key"].to_s.start_with?("subscription-#{Subscription.sole.id}-plan-plus-") &&
        form["items"] == { "0" => { "id" => "si_test_1", "price" => StripeStub::PRICES["plus"] } } &&
        form["proration_behavior"] == "create_prorations" && form["metadata"] == { "plan" => "plus" } &&
        form["expand"] == EXPAND_FORM && !form.key?("payment_behavior")
    end
  end

  test "changing to the plan already in Stripe writes nothing, and each change has its own key" do
    subscribe
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :success
    assert_equal "pro", response.parsed_body.dig("subscription", "plan")
    assert_not_requested :post, SUBSCRIPTION

    # Pro to Plus and back to Pro twice: a repeated change is a new write to
    # Stripe, never the answer it kept for an earlier key.
    keys = []
    %w[plus pro plus pro].each_cons(2) do |from, to|
      stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: from))
      stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
        keys << request.headers["Idempotency-Key"]
        subscription_object(plan: to)
      end
      json_post "/subscription/plan", { plan: to }
      assert_response :success
      assert_equal to, response.parsed_body.dig("subscription", "plan")
    end
    assert_equal 3, keys.size
    assert_equal 3, keys.uniq.size
  end

  test "change plan is refused without a subscription, for one set to end, and for an unknown plan" do
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :conflict
    subscribe(cancel_at_period_end: true)
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :conflict
    json_post "/subscription/plan", { plan: "enterprise" }
    assert_response :unprocessable_entity
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "change plan refuses a retired plan, and a subscriber on a retired plan can move to an offered one" do
    row = subscribe
    Plan.find_by!(key: "plus").update!(offered: false)
    Plan.find_by!(key: "starter").update!(offered: false)
    json_post "/subscription/plan", { plan: "starter" }
    assert_response :unprocessable_entity
    assert_equal "Choose one of the plans.", response.parsed_body["error"]
    assert_not_requested :any, /api\.stripe\.com/
    assert_equal "plus", state["plan"], "the retired plan is still the subscriber's"

    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      assert_equal StripeStub::PRICES["pro"], stripe_form(request).dig("items", "0", "price")
      subscription_object(plan: "pro")
    end
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :success
    assert_requested update, times: 1
    assert_equal "pro", row.reload.plan
  end

  test "a subscription Stripe already set to end refuses the change and settles the snapshot" do
    subscribe
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(cancel_at_period_end: true))
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :conflict
    assert Subscription.sole.cancel_at_period_end
    assert_not_requested :post, SUBSCRIPTION
  end

  # -- Cancel (FR-015) --

  test "cancel sets the subscription to end with its paid period, with no Stripe page" do
    subscribe
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    stub_stripe(:post, "/subscriptions/sub_test_1", subscription_object(cancel_at_period_end: true))

    json_post "/subscription/cancel"
    assert_response :success
    assert_equal({ "status" => "cancelled", "plan" => "plus", "ends_on" => "2027-01-15T00:00:00Z" },
      response.parsed_body.fetch("subscription").except("payment_method"))
    assert Subscription.sole.cancel_at_period_end
    assert_requested(:post, SUBSCRIPTION, times: 1) do |request|
      request.headers["Idempotency-Key"].to_s.start_with?("subscription-#{Subscription.sole.id}-cancel-") &&
        stripe_form(request) == { "cancel_at_period_end" => "true", "expand" => EXPAND_FORM }
    end
    assert_not_requested :post, "#{StripeStub::API}/billing_portal/sessions"

    json_post "/subscription/cancel"
    assert_response :success
    assert_equal "cancelled", response.parsed_body.dig("subscription", "status")
    assert_requested :post, SUBSCRIPTION, times: 1
  end

  test "cancel while a payment is due keeps the payment due" do
    subscribe(status: "past_due", failed_invoice_id: "in_test_1", failed_amount_cents: 2000,
      first_failed_at: Time.utc(2026, 12, 15), payment_due_by: Time.utc(2026, 12, 29))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(status: "past_due"))
    stub_stripe(:post, "/subscriptions/sub_test_1", subscription_object(status: "past_due", cancel_at_period_end: true))
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)
    json_post "/subscription/cancel"
    assert_response :success
    assert_equal "payment_due", response.parsed_body.dig("subscription", "status")
    assert Subscription.sole.cancel_at_period_end
  end

  test "cancel is refused without a subscription that has not ended" do
    json_post "/subscription/cancel"
    assert_response :conflict
    subscribe(status: "canceled")
    json_post "/subscription/cancel"
    assert_response :conflict
    assert_not_requested :any, /api\.stripe\.com/
  end

  # -- A reviewed change whose answer Stripe lost --

  def reviewed_remote(plan)
    object = subscription_object(plan: plan)
    object[:items][:data][0][:price].merge!(currency: "usd", unit_amount: plan == "pro" ? 10_000 : 2000,
      recurring: { interval: "month", interval_count: 1 })
    object
  end

  test "a customer's confirmation sent again after Stripe lost its answer leaves the change to the customer, in either order" do
    [true, false].each do |event_first|
      BillingActivity.delete_all
      Subscription.delete_all
      StripeCustomer.delete_all
      bind_customer
      @remote = reviewed_remote("plus")
      Billing::Sync.apply!(Stripe::Subscription.construct_from(@remote))
      stub_stripe(:get, "/subscriptions/sub_test_1") { @remote }
      stub_stripe(:post, "/invoices/create_preview") do |request|
        date = stripe_form(request).dig("subscription_details", "proration_date").to_i
        preview_object.merge(lines: { has_more: false, data: [{ amount: 8000, currency: "usd", period: { start: date },
          parent: { subscription_item_details: { subscription_item: "si_test_1", proration: true } } }] })
      end
      json_post "/subscription/review", { operation: "change", plan: "pro" }
      assert_response :success
      token = response.parsed_body.dig("review", "token")
      keys = []
      stub_request(:post, SUBSCRIPTION).to_return do |request|
        keys << request.headers["Idempotency-Key"]
        @remote = reviewed_remote("pro")
        raise Net::ReadTimeout
      end
      json_post "/subscription/confirm", { token: token }
      assert_response :bad_gateway

      payload = JSON.parse(event_payload("customer.subscription.updated", @remote))
      payload["request"] = { id: "req_lost", idempotency_key: keys.uniq.sole }
      payload.fetch("data")["previous_attributes"] = { items: { data: [{ id: "si_test_1", price: { id: StripeStub::PRICES["plus"] } }] } }
      if event_first
        deliver JSON.generate(payload)
        assert_response :ok
      end
      json_post "/subscription/confirm", { token: token }
      assert_response :conflict
      unless event_first
        deliver JSON.generate(payload)
        assert_response :ok
      end

      change = BillingActivity.where(kind: "plan_changed").sole
      assert_equal ["customer", @user.id, "plus", "pro"], change.values_at(:actor, :actor_id, :previous_plan, :plan),
        event_first ? "event first" : "event last"
    end
  end

  # -- Shared refusals --

  test "the new calls need a native session, answer 503 with billing off and 502 when Stripe fails" do
    browser = UserSession.issue(@user, "browser")
    get "/subscription/receipts", headers: auth(browser)
    assert_response :unauthorized
    json_post "/subscription/plan", { plan: "pro" }, token: browser
    assert_response :unauthorized
    json_post "/subscription/cancel", {}, token: browser
    assert_response :unauthorized

    subscribe
    stub_stripe(:get, "/invoices", { error: { type: "invalid_request_error", message: "Refused" } }, status: 400)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    stub_stripe(:post, "/subscriptions/sub_test_1", { error: { type: "invalid_request_error", message: "Refused" } }, status: 400)
    get "/subscription/receipts", headers: auth
    assert_response :bad_gateway
    json_post "/subscription/cancel"
    assert_response :bad_gateway
    assert_not Subscription.sole.cancel_at_period_end

    ENV.delete("STRIPE_SECRET_KEY")
    get "/subscription/receipts", headers: auth
    assert_response :service_unavailable
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :service_unavailable
    json_post "/subscription/cancel"
    assert_response :service_unavailable
  end
end
