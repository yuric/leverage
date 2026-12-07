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

  # Finding 3 of the sandbox rehearsal: the portal's payment method flow
  # sets only the Customer's default, and Stripe charges the subscription's
  # own default first, which Checkout set. So when the Customer's default
  # card changes, the service moves the subscription onto it, and while a
  # payment is due pays the open invoice with it (FR-019).
  def new_default_card
    card_method.merge(id: "pm_test_2", card: card_method[:card].merge(brand: "mastercard", last4: "4444"))
  end

  def subscription_with_new_customer_default(status: "past_due", payment_method: card_method, customer: "cus_test_1")
    subscription_object(status: status, payment_method: payment_method, customer: customer).tap do |remote|
      remote[:customer][:invoice_settings][:default_payment_method] = new_default_card
      remote[:latest_invoice] = "in_test_1"
    end
  end

  # A customer.updated whose previous attributes name the earlier default
  # card, as Stripe sends when the default changes; or, with `changed`, the
  # attributes that did change instead.
  def card_change_event(id: "evt_#{SecureRandom.hex(8)}", customer: "cus_test_1", changed: nil)
    payload = JSON.parse(event_payload("customer.updated",
      customer_object(customer).merge(invoice_settings: { default_payment_method: "pm_test_2" }), id: id))
    payload.fetch("data")["previous_attributes"] = changed || { invoice_settings: { default_payment_method: "pm_test_1" } }
    JSON.generate(payload)
  end

  def payment_due_on_old_card
    subscription_event("customer.subscription.created")
    subscription_event(status: "past_due")
    invoice_event("invoice.payment_failed", created: Time.utc(2027, 1, 15, 9))
    assert_equal "payment_due", state.fetch("status")
  end

  def stub_move(status: "past_due")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_with_new_customer_default(status: status))
    stub_stripe(:post, "/subscriptions/sub_test_1", subscription_with_new_customer_default(status: status, payment_method: new_default_card))
  end

  def assert_moved(times: 1, event: nil)
    assert_requested(:post, "#{StripeStub::API}/subscriptions/sub_test_1", times: times) do |request|
      stripe_form(request)["default_payment_method"] == "pm_test_2" &&
        request.headers["Idempotency-Key"].start_with?("recover-payment-method-sub_test_1-pm_test_2-#{event}")
    end
  end

  def assert_nothing_written
    assert_not_requested :post, %r{/v1/subscriptions/}
    assert_not_requested :post, %r{/v1/invoices/in_test_1/pay}
  end

  test "a new default card while a payment is due moves the subscription onto it and pays the failed invoice" do
    payment_due_on_old_card
    stub_move
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)
    stub_stripe(:post, "/invoices/in_test_1/pay", invoice_object(status: "paid"))

    deliver card_change_event(id: "evt_test_card")
    assert_response :ok

    assert_moved(event: "evt_test_card")
    assert_requested(:post, "#{StripeStub::API}/invoices/in_test_1/pay", times: 1) do |request|
      stripe_form(request) == { "payment_method" => "pm_test_2" } &&
        request.headers["Idempotency-Key"] == "recover-invoice-in_test_1-pm_test_2-evt_test_card"
    end
    assert_equal "4444", state.dig("payment_method", "last4")
    # The payment due clears when Stripe reports the invoice paid (FR-019).
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(payment_method: new_default_card))
    invoice_event("invoice.paid", created: Time.current, status: "paid")
    assert_equal "active", state.fetch("status")
  end

  test "a declined retry on the new card leaves the payment due and the event handled" do
    payment_due_on_old_card
    stub_move
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)
    stub_stripe(:post, "/invoices/in_test_1/pay",
      { error: { type: "card_error", code: "card_declined", decline_code: "generic_decline", message: "Your card was declined." } }, status: 402)

    deliver card_change_event
    assert_response :ok
    assert_equal 1, StripeEvent.where(event_type: "customer.updated").count
    assert_equal "payment_due", state.fetch("status")
  end

  test "a payment that fails for another reason is asked for again when the event is delivered again" do
    payment_due_on_old_card
    stub_move
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)
    stub_stripe(:post, "/invoices/in_test_1/pay", { error: { type: "api_error", message: "unavailable" } }, status: 500)
    payload = card_change_event(id: "evt_test_again")
    deliver payload
    assert_response :service_unavailable
    assert_equal 0, StripeEvent.where(id: "evt_test_again").count

    # Stripe moved the subscription before the payment failed.
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_with_new_customer_default(payment_method: new_default_card))
    stub_stripe(:post, "/invoices/in_test_1/pay", invoice_object(status: "paid"))
    deliver payload
    assert_response :ok
    assert_moved(event: "evt_test_again")
    assert_requested(:post, "#{StripeStub::API}/invoices/in_test_1/pay", at_least_times: 2) do |request|
      request.headers["Idempotency-Key"] == "recover-invoice-in_test_1-pm_test_2-evt_test_again"
    end
  end

  test "a customer update that does not change the default card moves nothing" do
    payment_due_on_old_card
    stub_move
    deliver card_change_event(changed: { name: "Earlier name" })
    assert_response :ok
    deliver event_payload("customer.updated", customer_object)
    assert_response :ok
    assert_nothing_written
  end

  test "a customer update while the subscription already uses the new default pays nothing new" do
    subscription_event("customer.subscription.created")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_with_new_customer_default(status: "active", payment_method: new_default_card))
    deliver card_change_event
    assert_response :ok
    assert_nothing_written
  end

  test "an invoice that is no longer open, or belongs to another subscription or Customer, is not paid" do
    [invoice_object(status: "paid"), invoice_object(subscription: "sub_test_other"),
      invoice_object.merge(customer: "cus_test_other")].each_with_index do |invoice, index|
      payment_due_on_old_card if index.zero?
      stub_move
      stub_stripe(:get, "/invoices/in_test_1", invoice)
      deliver card_change_event
      assert_response :ok
      assert_moved(times: index + 1)
      assert_not_requested :post, %r{/v1/invoices/in_test_1/pay}
    end
  end

  test "a new default card while no payment is due moves the subscription onto it and pays nothing" do
    %w[active trialing].each do |status|
      subscription_event("customer.subscription.created", status: status)
      stub_move(status: status)
      deliver card_change_event(id: "evt_test_#{status}")
      assert_response :ok
      assert_moved(event: "evt_test_#{status}")
      assert_not_requested :get, %r{/v1/invoices/}
      assert_not_requested :post, %r{/v1/invoices/in_test_1/pay}
    end
    assert_equal "4444", state.dig("payment_method", "last4")
  end

  test "a new default card leaves a canceled, unpaid or incomplete subscription untouched" do
    %w[canceled unpaid incomplete].each do |status|
      subscription_event("customer.subscription.created", status: status)
      stub_stripe(:get, "/subscriptions/sub_test_1", subscription_with_new_customer_default(status: status))
      deliver card_change_event
      assert_response :ok
    end
    assert_nothing_written
  end

  test "two card changes each move the subscription under their own key" do
    subscription_event("customer.subscription.created")
    # Both deliveries read the subscription before either move landed.
    stub_move(status: "active")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_with_new_customer_default(status: "active"))
    deliver card_change_event(id: "evt_test_first")
    deliver card_change_event(id: "evt_test_second")
    assert_moved(event: "evt_test_first")
    assert_moved(event: "evt_test_second")
    assert_equal 2, StripeEvent.where(event_type: "customer.updated").count
  end

  test "a subscription whose Customer is not the event's is left alone" do
    subscription_event("customer.subscription.created")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_with_new_customer_default(status: "active", customer: "cus_test_other"))
    deliver card_change_event
    assert_response :ok
    assert_nothing_written
  end

  test "a new default card on another environment's or another account's Customer is ignored" do
    live = User.create!(email_address: "live@example.test", password: "example secure passphrase", verified_at: Time.current)
    StripeCustomer.create!(user: live, livemode: true, customer_id: "cus_test_live")
    Subscription.create!(user: live, livemode: true, stripe_subscription_id: "sub_test_live", status: "active",
      stripe_created_at: Time.current)
    subscription_event("customer.subscription.created")
    stub_move(status: "active")
    stub_stripe(:get, "/subscriptions/sub_test_live", subscription_with_new_customer_default(status: "active"))

    deliver card_change_event(customer: "cus_test_live")
    assert_response :ok
    deliver card_change_event(customer: "cus_test_other")
    assert_response :ok
    assert_not_requested :get, %r{/v1/subscriptions/sub_test_live}
    assert_nothing_written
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
    restore = stub_stripe(:post, "/customers/cus_test_1", customer_object.merge(email: @user.email_address))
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
