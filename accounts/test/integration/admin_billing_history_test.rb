require "test_helper"
require "rake"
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

  test "Plans displays Stripe amounts and the actual recurring interval across the summary and history" do
    sign_in(@operator)
    subscription = remote
    price = subscription.items.data.first.price
    price[:currency] = "ugx"
    price[:unit_amount] = 500_000
    price[:recurring] = { interval: "year", interval_count: 2 }
    Billing::Sync.apply!(subscription)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription.to_hash)
    stub_stripe(:post, "/invoices/create_preview", preview_object(amount_due: 510_000, currency: "ugx"))
    invoices = [
      paid_invoice("in_shillings", amount_paid: 500_000).merge(currency: "ugx"),
      paid_invoice("in_yen", amount_paid: 1500).merge(currency: "jpy"),
      paid_invoice("in_forint", amount_paid: 123_450).merge(currency: "huf"),
      paid_invoice("in_dinar", amount_paid: 1500).merge(currency: "kwd")
    ]
    stub_stripe(:get, "/invoices", { object: "list", data: invoices, has_more: false })
    BillingActivity.record!(user: @customer, subscription_id: subscription.id, source: "refund", kind: "refund_succeeded",
      occurred_at: Time.current, amount_cents: 100_000, currency: "ugx")

    get @path
    assert_response :success
    assert_select "dd", "5000 UGX per 2 years"
    assert_select "dd", /5100 UGX\z/
    assert_select "td", "5000 UGX"
    assert_select "td", "¥1500 JPY"
    assert_select "td", "1234.50 HUF"
    assert_select "td", "15.000 KWD"
    assert_select "td", /Refund succeeded.*1000 UGX/
  end

  test "Plans displays a declined payment in its Stripe currency and handles an older record without one" do
    sign_in(@operator)
    subscription = remote(status: "past_due")
    Billing::Sync.apply!(subscription)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription.to_hash)
    stub_stripe(:get, "/invoices", { object: "list", data: [], has_more: false })
    row = Subscription.for(@customer)
    row.update!(failed_amount_cents: 500_000, failed_currency: "ugx", payment_due_by: 2.days.from_now)

    get @path
    assert_response :success
    assert_select "dd", /5000 UGX by/

    row.update!(failed_currency: nil)
    get @path
    assert_response :success
    assert_select "dd", /Amount unavailable\. Pay by/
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
  test "two cancellation requests in one second remain distinct across a resume and backfill" do
    Billing::Sync.apply!(remote)
    ending = remote(cancel_at_period_end: true)
    ending[:canceled_at] = Time.current.to_i
    Billing::Sync.apply!(ending, actor: "admin", actor_id: @operator.id, source: "first-cancel")
    Billing::Sync.apply!(remote, actor: "customer", actor_id: @customer.id, source: "resume")
    Billing::Sync.apply!(ending, actor: "customer", actor_id: @customer.id, source: "second-cancel")
    Billing::History.milestones!(@customer, ending)
    assert_equal %w[admin customer], BillingActivity.where(kind: "cancellation_requested").order(:id).pluck(:actor)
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

  test "replacing the default card records a method update even when both cards have the same masked details" do
    sub = subscription_object(created: 1.day.ago, payment_method: nil)
    sub[:customer][:invoice_settings][:default_payment_method] = card_method
    stub_stripe(:get, "/subscriptions/sub_test_1", sub)
    # The subscription has no card of its own, so it takes the Customer's
    # default (FR-019).
    stub_stripe(:post, "/subscriptions/sub_test_1", sub.merge(default_payment_method: card_method))
    Billing::Sync.apply!(Stripe::Subscription.construct_from(sub))
    old_method = "pm_old"
    payload = JSON.parse(event_payload("customer.updated", { id: "cus_test_1", object: "customer",
      invoice_settings: { default_payment_method: "pm_test_1" } }, id: "evt_method"))
    payload.fetch("data")["previous_attributes"] = { invoice_settings: { default_payment_method: old_method } }
    deliver JSON.generate(payload)
    activity = BillingActivity.find_by!(kind: "payment_method_updated")
    assert_equal "evt_method", activity.event_id
    assert_not_includes activity.to_json, old_method
    assert_not_includes activity.to_json, "pm_test_1"
  end

  test "invoice continuation stays bound to its customer and shows older invoices" do
    sign_in(@operator)
    requests = []
    stub_stripe(:get, "/invoices") do |request|
      query = Rack::Utils.parse_query(request.uri.query)
      requests << query
      assert_equal "cus_test_1", query["customer"]
      after = query["starting_after"]
      { object: "list", has_more: after.nil?, data: [paid_invoice(after ? "in_prev" : "in_first")] }
    end
    get @path
    older = css_select("a").find { |a| a.text == "Older invoices" }["href"]
    get older
    assert_response :success
    assert_select "a[href*=in_prev]", text: "Receipt"
    other = account("unrelated@example.test")
    StripeCustomer.create!(user: other, livemode: false, customer_id: "cus_unrelated")
    get older.sub(@customer.id, other.id)
    assert_response :bad_request
    assert_equal [nil, "in_first"], requests.pluck("starting_after")
  end

  test "the rollout job continues after a customer error and exits unsuccessfully without disclosing Stripe data" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("billing:backfill_history")
    later = account("later@example.test")
    StripeCustomer.create!(user: later, livemode: false, customer_id: "cus_later")
    stub_stripe(:get, "/subscriptions", { error: { type: "api_error", message: "private-customer-note" } }, status: 400)
    stub_request(:get, %r{https://api.stripe.com/v1/subscriptions\?}).with(query: hash_including("customer" => "cus_later"))
      .to_return(stripe_json({ object: "list", data: [subscription_object("sub_later").merge(customer: "cus_later")], has_more: false }))
    stub_stripe(:get, "/invoices", { object: "list", has_more: false, data: [] })
    out, err = capture_io do
      result = assert_raises(SystemExit) { Rake::Task["billing:backfill_history"].execute }
      refute result.success?
    end
    assert BillingActivity.exists?(user: later, kind: "started", subscription_id: "sub_later")
    assert_match(/1.*failed/i, err)
    refute_match(/private-customer-note|cus_test_1|subscriber@example/, out + err)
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
