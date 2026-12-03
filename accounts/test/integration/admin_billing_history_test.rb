require "test_helper"
require_relative "../support/admin_browser"

class AdminBillingHistoryTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  setup do
    @operator = account("operator@example.test", role: "admin")
    @customer = account("subscriber@example.test")
    @binding = StripeCustomer.create!(user: @customer, livemode: false, customer_id: "cus_test_1")
    @path = "/admin/users/#{@customer.id}/plans"
  end

  def remote(**options)
    data = subscription_object(**options)
    item = data.dig(:items, :data).first
    item[:price].merge!(currency: "usd", unit_amount: 1550, recurring: { interval: "month", interval_count: 1 })
    item[:current_period_start] = Time.utc(2026, 12, 15).to_i
    Stripe::Subscription.construct_from(data)
  end

  test "Plans displays the actual price, masked method, dated activity and live receipts to an admin" do
    sign_in(@operator)
    subscription = remote(cancel_at_period_end: true)
    Billing::Sync.apply!(subscription)
    invoice = paid_invoice("in_current")
    stub_stripe(:get, "/invoices") do |request|
      assert_equal "cus_test_1", Rack::Utils.parse_query(request.uri.query)["customer"]
      { object: "list", data: [invoice, invoice.merge(id: "in_other", customer: "cus_other", hosted_invoice_url: "https://invoice.stripe.com/other")], has_more: false }
    end
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription.to_hash)
    AdminChange.record!(@operator, @customer, "plan")
    get @path
    assert_response :success
    assert_select "h1", /Plans/
    assert_select "dd", /15.50.*USD.*month/
    assert_select "dd", /Visa.*4242/i
    assert_select "a[href=?]", invoice.fetch(:hosted_invoice_url), text: "Receipt"
    assert_select "a[href=?]", "https://invoice.stripe.com/other", count: 0
    assert_select "body", /outcome is unknown/i
    assert_select "body", /Subscription started/
    assert_not_includes BillingActivity.all.to_json, "4242"
    assert_not_includes BillingActivity.all.to_json, "invoice.stripe.com"
  end

  test "the Plans route refuses an ordinary account before accessing Stripe" do
    sign_in(@customer)
    get @path
    assert_response :forbidden
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "a delayed notification for an older ended subscription cannot replace a newer ended one" do
    current = remote(status: "canceled", created: 2.days.ago)
    Billing::Sync.apply!(current)
    old = Stripe::Subscription.construct_from(subscription_object("sub_old", status: "canceled", created: 1.month.ago))
    Billing::Sync.apply!(old)
    assert_equal current.id, Subscription.for(@customer).stripe_subscription_id
    assert_equal ["sub_old", "sub_test_1"], BillingActivity.where(kind: "ended").order(:subscription_id).pluck(:subscription_id)
  end

  test "confirmed actions retain the acting admin and both plans; repeats leave one outcome" do
    Billing::Sync.apply!(remote)
    2.times { Billing::Sync.apply!(remote(plan: "pro"), actor: "admin", actor_id: @operator.id, source: "review:10") }
    change = BillingActivity.where(kind: "plan_changed").sole
    assert_equal ["plus", "pro", @operator.id, "admin"], [change.previous_plan, change.plan, change.actor_id, change.actor]
    @customer.destroy!
    assert_empty BillingActivity.where(user_id: @customer.id)
  end
  test "a delayed signed change records the historical plans without reversing today's snapshot" do
    Billing::Sync.apply!(remote(plan: "starter"))
    historical = remote(plan: "pro").to_hash
    payload = JSON.parse(event_payload("customer.subscription.updated", historical, id: "evt_historical", created: 2.days.ago))
    payload.fetch("data")["previous_attributes"] = { items: { data: [{ id: "si_test_1", price: { id: StripeStub::PRICES["plus"] } }] } }
    stub_stripe(:get, "/subscriptions/sub_test_1", remote(plan: "starter").to_hash)
    deliver JSON.generate(payload)
    assert_response :ok
    change = BillingActivity.where(kind: "plan_changed").sole
    assert_equal ["plus", "pro", "unknown", "evt_historical"], change.values_at(:previous_plan, :plan, :actor, :event_id)
    assert_equal "starter", Subscription.for(@customer).plan
  end

  test "a matching Stripe event adds evidence to the operator's confirmed plan change" do
    Billing::Sync.apply!(remote)
    Billing::Sync.apply!(remote(plan: "pro"), actor: "admin", actor_id: @operator.id, source: "subscription-review-123")
    payload = JSON.parse(event_payload("customer.subscription.updated", remote(plan: "pro").to_hash, id: "evt_local"))
    payload["request"] = { id: "req_verified", idempotency_key: "subscription-review-123" }
    payload.fetch("data")["previous_attributes"] = { items: { data: [{ id: "si_test_1", price: { id: StripeStub::PRICES["plus"] } }] } }
    stub_stripe(:get, "/subscriptions/sub_test_1", remote(plan: "pro").to_hash)
    deliver JSON.generate(payload)
    change = BillingActivity.where(kind: "plan_changed").sole
    assert_equal ["admin", "evt_local", @operator.id], change.values_at(:actor, :event_id, :actor_id)
  end

  test "a signed outcome recovers the acting customer after a lost update response" do
    review = SubscriptionReview.create!(user: @customer, livemode: false, actor: "customer:#{@customer.id}",
      terms: { "action" => "resume", "customer" => "cus_test_1", "subscription" => "sub_test_1",
        "target_price" => StripeStub::PRICES["plus"] })
    payload = JSON.parse(event_payload("customer.subscription.updated", remote.to_hash, id: "evt_resumed"))
    payload["request"] = { id: "req_lost", idempotency_key: "subscription-review-#{review.id}" }
    payload.fetch("data")["previous_attributes"] = { cancel_at_period_end: true }
    stub_stripe(:get, "/subscriptions/sub_test_1", remote.to_hash)
    deliver JSON.generate(payload)
    activity = BillingActivity.find_by!(kind: "resumed")
    assert_equal ["customer", @customer.id, "evt_resumed"], activity.values_at(:actor, :actor_id, :event_id)
  end

  test "customer-only backfill traverses every page and its second run leaves one record per fact" do
    split = 1.month.ago.to_i
    subscription = subscription_object("sub_old", status: "canceled", created: 3.months.ago, cancel_at_period_end: true)
    subscription.merge!(customer: "cus_test_1", ended_at: split, canceled_at: split - 1.week.to_i)
    stub_stripe(:get, "/subscriptions") do |request|
      query = Rack::Utils.parse_query(request.uri.query)
      assert_equal ["cus_test_1", "all"], query.values_at("customer", "status")
      if query["starting_after"]
        assert_equal "sub_middle", query["starting_after"]
        { object: "list", url: "/v1/subscriptions", data: [subscription], has_more: false }
      else
        { object: "list", url: "/v1/subscriptions", data: [subscription_object("sub_middle").merge(customer: "cus_test_1")], has_more: true }
      end
    end
    invoice = paid_invoice("in_old").merge(parent: { subscription_details: { subscription: "sub_old" } })
    stub_stripe(:get, "/invoices") do |request|
      assert_equal "cus_test_1", Rack::Utils.parse_query(request.uri.query)["customer"]
      { object: "list", data: [invoice, invoice.merge(id: "in_stranger", customer: "cus_stranger")], has_more: false }
    end
    stub_stripe(:get, "/invoice_payments") do |request|
      assert_equal "in_old", Rack::Utils.parse_query(request.uri.query)["invoice"]
      { object: "list", has_more: false, data: [{ id: "inpay_old", invoice: "in_old", status: "paid", amount_paid: 2000,
        payment: { type: "charge", charge: { id: "ch_old", customer: "cus_test_1", amount_captured: 2000, currency: "usd" } } }] }
    end
    stub_stripe(:get, "/refunds") do |request|
      assert_equal "ch_old", Rack::Utils.parse_query(request.uri.query)["charge"]
      { object: "list", has_more: false, data: [{ id: "re_old", charge: "ch_old", amount: 700, currency: "usd",
        status: "succeeded", created: split - 100, metadata: { note: "private note" } }] }
    end
    2.times { Billing::HistoryBackfill.new(@binding).run }
    assert_equal %w[cancellation_requested ended paid refund_created started], BillingActivity.where(subscription_id: "sub_old").order(:kind).pluck(:kind)
    assert_equal 6, BillingActivity.count
    refund = BillingActivity.find_by!(kind: "refund_created")
    assert_equal [700, "usd", "succeeded", split - 100], [refund.amount_cents, refund.currency, refund.provider_status, refund.occurred_at.to_i]
    assert_not_includes refund.to_json, "private note"
    assert_nil Subscription.for(@customer)
  end

end
