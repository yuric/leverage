require "test_helper"

# Stripe's events (ADR 0023, FR-017 to FR-019): signature, environment,
# deduplication, and the state each event settles to.
class StripeWebhooksTest < ActionDispatch::IntegrationTest
  include StripeStub

  setup do
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    # A state read while a payment is due also asks Stripe again
    # (Billing::Reread); these tests settle the state through events, so
    # the list it reads holds nothing beyond them.
    stub_subscription_list
  end

  def state
    get "/subscription", headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :success
    response.parsed_body.fetch("subscription")
  end

  def subscription_event(type = "customer.subscription.updated", **attributes)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(**attributes))
    deliver event_payload(type, { id: "sub_test_1", object: "subscription" })
    assert_response :ok
  end

  def invoice_event(type, created:, **attributes)
    stub_stripe(:get, "/invoices/in_test_1", invoice_object(**attributes))
    deliver event_payload(type, { id: "in_test_1", object: "invoice" }, created: created)
    assert_response :ok
  end

  test "an event without a valid signature is refused and not recorded" do
    payload = event_payload("customer.subscription.updated", { id: "sub_test_1", object: "subscription" })
    deliver payload, signature: signature_for(payload, secret: "whsec_" + SecureRandom.alphanumeric(32))
    assert_response :bad_request
    deliver payload, signature: ""
    assert_response :bad_request
    deliver payload, signature: signature_for(payload, at: 10.minutes.ago)
    assert_response :bad_request
    deliver payload.sub("sub_test_1", "sub_test_2"), signature: signature_for(payload)
    assert_response :bad_request
    assert_equal 0, StripeEvent.count
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "an event from the other Stripe environment is refused" do
    deliver event_payload("customer.subscription.updated", { id: "sub_test_1", object: "subscription" }, livemode: true)
    assert_response :bad_request
    assert_equal 0, StripeEvent.count
  end

  test "a repeated event id is answered and does nothing" do
    retrieve = stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    payload = event_payload("customer.subscription.created", { id: "sub_test_1", object: "subscription", customer: "cus_test_1" }, id: "evt_test_once")
    deliver payload
    assert_response :ok
    deliver payload
    assert_response :ok
    assert_requested retrieve, times: 1
    assert_equal ["evt_test_once"], StripeEvent.pluck(:id)
  end

  test "a failure while handling answers an error and leaves the event for the next delivery" do
    stub_stripe(:get, "/subscriptions/sub_test_1", { error: { type: "api_error", message: "unavailable" } }, status: 500)
    payload = event_payload("customer.subscription.created", { id: "sub_test_1", object: "subscription" }, id: "evt_test_retry")
    deliver payload
    assert_response :service_unavailable
    assert_equal 0, StripeEvent.count

    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    deliver payload
    assert_response :ok
    assert_equal "active", state.fetch("status")
  end

  test "a unique violation while handling rolls the event back and answers an error Stripe retries" do
    payload = event_payload("customer.subscription.created", { id: "sub_test_1", object: "subscription" }, id: "evt_test_conflict")
    original = Billing::Sync.method(:subscription!)
    begin
      Billing::Sync.define_singleton_method(:subscription!) { |*, **| raise ActiveRecord::RecordNotUnique, "made-up conflict" }
      deliver payload
    ensure
      Billing::Sync.define_singleton_method(:subscription!, original)
    end
    assert_response :service_unavailable
    assert_equal 0, StripeEvent.count
  end

  test "checkout completion records the attempt and the subscription" do
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1", expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))

    deliver event_payload("checkout.session.completed", { id: "cs_test_1", object: "checkout.session" })
    assert_response :ok
    assert_equal "complete", CheckoutAttempt.sole.status
    assert_equal({ "status" => "active", "plan" => "pro", "renews_on" => "2027-01-15T00:00:00Z",
      "payment_method" => { "kind" => "card", "brand" => "visa", "last4" => "4242", "exp_month" => 12, "exp_year" => 2030 } }, state)
  end

  test "a subscription on a plan's former Price keeps that plan, and an unknown Price has none" do
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")
    subscription_event(plan: "price_test_plus")
    assert_equal "plus", state["plan"]
    assert_equal "plus", Subscription.sole.plan
    subscription_event(plan: "price_test_plus_2")
    assert_equal "plus", Subscription.sole.plan
    subscription_event(plan: "price_other")
    assert_nil Subscription.sole.plan
    assert_equal "none", state["status"]
  end

  test "a renewal still resolves a retired plan after its admin clears the Price" do
    subscription_event(plan: "price_test_plus")
    Plan.find_by!(key: "plus").update!(offered: false, stripe_price_id: nil)
    subscription_event(plan: "price_test_plus")
    assert_equal ["active", "plus"], state.values_at("status", "plan")
    assert_equal "plus", Subscription.sole.plan
  end

  test "checkout expiry closes the attempt" do
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_test_1", expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "expired"))
    deliver event_payload("checkout.session.expired", { id: "cs_test_1", object: "checkout.session" })
    assert_response :ok
    assert_equal "expired", CheckoutAttempt.sole.status
    assert_equal "none", state.fetch("status")
  end

  test "a failed payment is due fourteen days after the first failed attempt, and clears when paid" do
    subscription_event("customer.subscription.created")
    first_failure = Time.utc(2027, 1, 15, 9, 0, 0)
    subscription_event(status: "past_due")
    invoice_event("invoice.payment_failed", created: first_failure)
    expected = { "status" => "payment_due", "payment_due" => { "plan" => "plus", "invoice_id" => "in_test_1", "amount_cents" => 2000, "currency" => "usd",
      "declined_on" => "2027-01-15T09:00:00Z", "pay_by" => "2027-01-29T09:00:00Z",
      "period_ends_on" => "2027-01-15T00:00:00Z" } }
    assert_equal expected, state.except("payment_method")

    invoice_event("invoice.payment_failed", created: first_failure + 3.days, attempt_count: 2)
    assert_equal expected, state.except("payment_method")

    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    invoice_event("invoice.paid", created: first_failure + 4.days, status: "paid")
    assert_equal({ "status" => "active", "plan" => "plus", "renews_on" => "2027-01-15T00:00:00Z" }, state.except("payment_method"))
    row = Subscription.sole
    assert_nil row.failed_invoice_id
    assert_nil row.payment_due_by
  end

  # The state names the failed invoice, so a client can tell one failed
  # payment from another without comparing amounts and dates: an earlier
  # first failure revises the dates of the same invoice, another invoice
  # is another payment, and settling an invoice that is no longer the
  # failed one leaves the payment due as it is.
  test "a failed payment names its invoice through an earlier first failure, and another invoice names its own" do
    subscription_event("customer.subscription.created")
    subscription_event(status: "past_due")
    invoice_event("invoice.payment_failed", created: Time.utc(2027, 1, 16, 9))
    assert_equal ["in_test_1", "2027-01-16T09:00:00Z"], state.fetch("payment_due").values_at("invoice_id", "declined_on")

    invoice_event("invoice.payment_failed", created: Time.utc(2027, 1, 15, 9))
    assert_equal ["in_test_1", "2027-01-15T09:00:00Z"], state.fetch("payment_due").values_at("invoice_id", "declined_on")

    stub_stripe(:get, "/invoices/in_test_2", invoice_object("in_test_2"))
    deliver event_payload("invoice.payment_failed", { id: "in_test_2", object: "invoice" }, created: Time.utc(2027, 2, 15, 9))
    assert_response :ok
    assert_equal ["in_test_2", "2027-02-15T09:00:00Z"], state.fetch("payment_due").values_at("invoice_id", "declined_on")

    invoice_event("invoice.paid", created: Time.utc(2027, 2, 15, 10), status: "paid")
    assert_equal ["in_test_2", "2027-02-15T09:00:00Z"], state.fetch("payment_due").values_at("invoice_id", "declined_on")

    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    stub_stripe(:get, "/invoices/in_test_2", invoice_object("in_test_2", status: "paid"))
    deliver event_payload("invoice.paid", { id: "in_test_2", object: "invoice" }, created: Time.utc(2027, 2, 16, 9))
    assert_response :ok
    assert_nil state["payment_due"]
    assert_not_includes response.body, "in_test_2"
  end

  test "a late failure event for an invoice already paid changes nothing" do
    subscription_event("customer.subscription.created")
    invoice_event("invoice.payment_failed", created: 1.day.ago, status: "paid")
    assert_equal "active", state.fetch("status")
  end

  test "cancelling at the period end shows the end date, and deletion ends the subscription" do
    subscription_event("customer.subscription.created")
    subscription_event(cancel_at_period_end: true)
    assert_equal({ "status" => "cancelled", "plan" => "plus", "ends_on" => "2027-01-15T00:00:00Z" }, state.except("payment_method"))

    subscription_event("customer.subscription.deleted", status: "canceled")
    assert_equal({ "status" => "none" }, state)
  end

  test "a failed payment at the deadline ends with the subscription" do
    subscription_event("customer.subscription.created")
    invoice_event("invoice.payment_failed", created: 14.days.ago)
    assert_equal "payment_due", state.fetch("status")
    subscription_event("customer.subscription.deleted", status: "canceled")
    assert_equal({ "status" => "none" }, state)
    assert_nil Subscription.sole.payment_due_by
  end

  test "a late event about an ended subscription never replaces a newer one" do
    subscription_event("customer.subscription.created", created: 1.day.ago)
    stub_stripe(:get, "/subscriptions/sub_test_old", subscription_object("sub_test_old", status: "canceled", created: 30.days.ago))
    deliver event_payload("customer.subscription.deleted", { id: "sub_test_old", object: "subscription" })
    assert_response :ok
    assert_equal "sub_test_1", Subscription.sole.stripe_subscription_id
    assert_equal "active", state.fetch("status")
  end

  test "an older update delivered after a newer one leaves Stripe's current state" do
    subscription_event("customer.subscription.created")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(cancel_at_period_end: true))
    deliver event_payload("customer.subscription.updated", { id: "sub_test_1", object: "subscription", cancel_at_period_end: true },
      created: 1.minute.ago)
    assert_response :ok
    # The earlier update, which still carries the subscription as it was,
    # arrives last: the service reads Stripe instead of the payload.
    deliver event_payload("customer.subscription.updated", { id: "sub_test_1", object: "subscription", cancel_at_period_end: false },
      created: 2.minutes.ago)
    assert_response :ok
    assert_equal "cancelled", state.fetch("status")
    assert Subscription.sole.cancel_at_period_end
  end

  test "a failed payment in a zero-decimal currency keeps its amount and names its currency" do
    subscription_event("customer.subscription.created")
    stub_stripe(:get, "/invoices/in_test_1", invoice_object(amount_due: 1500).merge(currency: "jpy"))
    deliver event_payload("invoice.payment_failed", { id: "in_test_1", object: "invoice" }, created: Time.utc(2027, 1, 15, 9))
    assert_response :ok
    assert_equal({ "plan" => "plus", "invoice_id" => "in_test_1", "amount_cents" => 1500, "currency" => "jpy", "declined_on" => "2027-01-15T09:00:00Z",
      "pay_by" => "2027-01-29T09:00:00Z", "period_ends_on" => "2027-01-15T00:00:00Z" }, state.fetch("payment_due"))
  end

  test "a change of the default payment method refreshes the summary" do
    subscription_event("customer.subscription.created")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(payment_method: card_method(wallet: "apple_pay")))
    deliver event_payload("customer.updated", customer_object)
    assert_response :ok
    assert_equal "apple_pay", state.dig("payment_method", "kind")
  end

  # The account's email is the Customer's (FR-022). An email changed in
  # Stripe, whatever changed it, is put back.
  test "a Customer email that differs from the account's is set back to the account's" do
    restore = stub_stripe(:post, "/customers/cus_test_1", customer_object.merge(email: @user.email_address))
    deliver event_payload("customer.updated", customer_object.merge(email: "elsewhere@example.test"), id: "evt_test_drift")
    assert_response :ok
    assert_requested(:post, "#{StripeStub::API}/customers/cus_test_1", times: 1) do |request|
      stripe_form(request) == { "email" => "subscriber@example.test" } &&
        request.headers["Idempotency-Key"].to_s.start_with?("email-restore-evt_test_drift-")
    end
    assert_equal "subscriber@example.test", @user.reload.email_address

    # The event of that update carries the account's email: nothing more.
    deliver event_payload("customer.updated", customer_object.merge(email: "subscriber@example.test"))
    assert_response :ok
    assert_requested restore, times: 1

    # A Customer the service does not bind is not its to change.
    deliver event_payload("customer.updated", customer_object("cus_test_other").merge(email: "elsewhere@example.test"))
    assert_response :ok
    assert_not_requested :post, %r{/customers/cus_test_other}
  end

  test "a failed email restore answers 503 and records no event, so Stripe delivers it again" do
    stub_stripe(:post, "/customers/cus_test_1", { error: { type: "api_error", message: "made-up outage" } }, status: 500)
    deliver event_payload("customer.updated", customer_object.merge(email: "elsewhere@example.test"), id: "evt_test_retry")
    assert_response :service_unavailable
    assert_not StripeEvent.exists?("evt_test_retry")

    # Count only Stripe's next delivery, not the gem's own retries above.
    WebMock::RequestRegistry.instance.reset!
    restore =stub_stripe(:post, "/customers/cus_test_1", customer_object.merge(email: @user.email_address))
    deliver event_payload("customer.updated", customer_object.merge(email: "elsewhere@example.test"), id: "evt_test_retry")
    assert_response :ok
    assert_requested restore, times: 1
    assert StripeEvent.exists?("evt_test_retry")
  end

  test "an event for a customer the service does not know is answered and ignored" do
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(customer: "cus_test_unknown"))
    deliver event_payload("customer.subscription.created", { id: "sub_test_1", object: "subscription" })
    assert_response :ok
    assert_equal 0, Subscription.count
  end

  test "without Stripe configured the webhook answers 503" do
    ENV.delete("STRIPE_WEBHOOK_SECRET")
    deliver event_payload("customer.subscription.created", { id: "sub_test_1", object: "subscription" })
    assert_response :service_unavailable
  end

  # With EnableBilling=false the web task has neither secret, and Stripe
  # keeps the event to deliver again.
  test "with neither Stripe secret the webhook answers 503 before reading the event, and records and changes nothing" do
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(cancel_at_period_end: true))
    payload = event_payload("customer.subscription.updated", { id: "sub_test_1", object: "subscription", customer: "cus_test_1" })
    signature = signature_for(payload)
    StripeStub.environment.each_key { |name| ENV.delete(name) }

    deliver payload, signature: signature
    assert_response :service_unavailable
    post "/stripe/webhook", params: "{}", headers: { "Content-Type" => "application/json" }
    assert_response :service_unavailable
    assert_equal [0, 0], [StripeEvent.count, Subscription.count]
    assert_not_requested :any, /stripe\.com/

    # Stripe delivers the same event again once billing is back on.
    ENV.update(StripeStub.environment)
    deliver payload, signature: signature
    assert_response :ok
    assert Subscription.sole.cancel_at_period_end
  end
end
