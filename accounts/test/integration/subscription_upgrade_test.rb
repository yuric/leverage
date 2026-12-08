require "test_helper"

# An upgrade is charged when it is made, and a downgrade is credited on the
# next payment (ADR 0053, FR-014), with Stripe stubbed at the HTTP layer.
# Stripe holds an upgrade whose charge fails as a pending update: the plan
# stays as it was, and nothing on it is due.
class SubscriptionUpgradeTest < ActionDispatch::IntegrationTest
  include StripeStub

  SUBSCRIPTION = "#{StripeStub::API}/subscriptions/sub_test_1".freeze
  AMOUNTS = { "starter" => 700, "plus" => 2000, "pro" => 10_000 }.freeze
  INVOICE_URL = "https://invoice.stripe.com/i/acct_test/in_upgrade".freeze

  setup do
    @user = User.create!(email_address: "upgrader@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    @end = 20.days.from_now.change(usec: 0)
    @row = Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1",
      stripe_created_at: 10.days.ago, plan: "plus", status: "active", current_period_end: @end)
    stub_subscription_list
    stub_stripe(:get, "/invoices", { object: "list", data: [], has_more: false })
    @remote = remote("plus")
    stub_stripe(:get, "/subscriptions/sub_test_1") { @remote }
    stub_stripe(:post, "/invoices/create_preview") do |request|
      details = stripe_form(request).fetch("subscription_details", {})
      next preview_object unless details.key?("proration_date")

      date = details.fetch("proration_date").to_i
      preview_object.merge(lines: { has_more: false, data: [{ amount: proration(details.dig("items", "0", "price")), currency: "usd", period: { start: date },
        parent: { subscription_item_details: { subscription_item: "si_test_1", proration: true } } }] })
    end
  end

  def remote(plan, pending: nil, latest_invoice: "in_renewal", ending: false)
    object = subscription_object(plan: plan, period_end: @end, cancel_at_period_end: ending)
    item = object[:items][:data].first
    item[:quantity] = 1
    item[:price].merge!(unit_amount: AMOUNTS.fetch(plan), currency: "usd", recurring: { interval: "month", interval_count: 1 })
    object.merge(latest_invoice: latest_invoice, pending_update: pending && {
      expires_at: 23.hours.from_now.to_i, cancel_at_period_end: ending ? false : nil, metadata: nil,
      subscription_items: [{ id: "si_test_1", object: "subscription_item", price: { id: StripeStub::PRICES.fetch(pending),
        object: "price", unit_amount: AMOUNTS.fetch(pending), currency: "usd" } }] })
  end

  # Stripe's answer to an upgrade whose charge fails: held as a pending
  # update when it was sent pending_if_incomplete, and otherwise made at
  # once, with its invoice left open.
  def declined(request)
    return remote("pro", latest_invoice: "in_upgrade") unless stripe_form(request)["payment_behavior"] == "pending_if_incomplete"

    remote("plus", pending: "pro", latest_invoice: "in_upgrade")
  end

  # This change's proration, half a period of the difference, from the
  # Price Stripe holds now.
  def proration(target_price)
    current = @remote[:items][:data].first[:price][:unit_amount]
    (AMOUNTS.fetch(StripeStub::PRICES.key(target_price)) - current) / 2
  end

  def upgrade_invoice(status: "open", intent: "requires_payment_method")
    invoice_object("in_upgrade", status: status, amount_due: 4000).merge(billing_reason: "subscription_update",
      hosted_invoice_url: INVOICE_URL,
      payments: { object: "list", has_more: false, data: [{ object: "invoice_payment", status: status == "paid" ? "paid" : "open",
        payment: { type: "payment_intent", payment_intent: { id: "pi_upgrade", object: "payment_intent", status: intent } } }] })
  end

  def call(path, params = {})
    post "/subscription/#{path}", params: params, as: :json,
      headers: { "Authorization" => "Bearer #{@token}", "X-Leverage-Billing-Review" => "1" }
  end

  def review(plan, operation: "change")
    call "review", { operation: operation, plan: plan }
    assert_response :success
    response.parsed_body.fetch("review")
  end

  def state
    get "/subscription", headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :success
    response.parsed_body.fetch("subscription")
  end

  def event(type, object, previous: nil)
    payload = JSON.parse(event_payload(type, object))
    payload.fetch("data")["previous_attributes"] = previous if previous
    JSON.generate(payload)
  end

  test "an upgrade is reviewed as charged now, and a paid one changes the plan at once" do
    terms = review("pro")
    assert_equal true, terms.fetch("charged_now")
    assert_equal 4000, terms.fetch("adjustment_cents")

    keys = []
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      keys << request.headers["Idempotency-Key"]
      form = stripe_form(request)
      assert_equal "always_invoice", form["proration_behavior"]
      assert_equal "pending_if_incomplete", form["payment_behavior"]
      assert_equal Time.iso8601(terms.fetch("effective_at")).to_i.to_s, form["proration_date"]
      assert_equal({ "0" => { "id" => "si_test_1", "price" => StripeStub::PRICES["pro"] } }, form["items"])
      assert_equal({ "plan" => "pro" }, form["metadata"])
      @remote = remote("pro", latest_invoice: "in_upgrade")
    end
    call "confirm", { token: terms.fetch("token") }
    assert_response :success
    assert_equal "pro", response.parsed_body.dig("subscription", "plan")
    assert_equal "pro", @row.reload.plan
    assert_not @row.payment_due?
    assert_requested update, times: 1
    assert_match(/\Asubscription-review-/, keys.sole)
  end

  test "a declined upgrade keeps the plan, records no payment due and answers that the payment did not go through" do
    terms = review("pro")
    stub_stripe(:post, "/subscriptions/sub_test_1") { |request| @remote = declined(request) }
    stub_stripe(:get, "/invoices/in_upgrade") { upgrade_invoice }

    call "confirm", { token: terms.fetch("token") }
    assert_response :payment_required
    assert_equal({ "error" => "Your payment didn't go through, so your plan hasn't changed. Update your payment method, then pay on Stripe's page.",
      "code" => "upgrade_payment_failed", "invoice_url" => INVOICE_URL }, response.parsed_body)
    assert_equal "plus", @row.reload.plan
    assert_not @row.payment_due?

    # Stripe's failure event for the upgrade's own invoice opens nothing.
    deliver event("invoice.payment_failed", upgrade_invoice)
    assert_response :ok
    assert_not @row.reload.payment_due?, "no Card declined: nothing on the current plan is due"
    assert_nil @row.failed_invoice_id
    assert_equal "active", state.fetch("status")
    assert_equal "plus", state.fetch("plan")
  end

  test "a renewal that fails while an upgrade is pending is still a payment due" do
    @remote = remote("plus", pending: "pro", latest_invoice: "in_upgrade")
    renewal = invoice_object("in_renewal").merge(billing_reason: "subscription_cycle")
    stub_stripe(:get, "/invoices/in_renewal", renewal)
    deliver event("invoice.payment_failed", renewal)
    assert_response :ok
    assert @row.reload.payment_due?
    assert_equal "in_renewal", @row.failed_invoice_id
  end

  test "an upgrade that needs the bank's confirmation links Stripe's invoice page" do
    terms = review("pro")
    stub_stripe(:post, "/subscriptions/sub_test_1") { |request| @remote = declined(request) }
    stub_stripe(:get, "/invoices/in_upgrade") { upgrade_invoice(intent: "requires_action") }

    call "confirm", { token: terms.fetch("token") }
    assert_response :payment_required
    assert_equal "upgrade_needs_authentication", response.parsed_body.fetch("code")
    assert_equal INVOICE_URL, response.parsed_body.fetch("invoice_url")
    assert_equal "plus", @row.reload.plan
    assert_not @row.payment_due?
    assert_requested(:get, %r{/v1/invoices/in_upgrade\?expand}) do |request|
      CGI.unescape(request.uri.query.to_s).include?("payments.data.payment.payment_intent")
    end
  end

  test "a released build's direct plan change charges an upgrade too, and answers a decline the same way" do
    keys = []
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      keys << request.headers["Idempotency-Key"]
      form = stripe_form(request)
      assert_equal %w[always_invoice pending_if_incomplete], form.values_at("proration_behavior", "payment_behavior")
      @remote = remote("plus", pending: "pro", latest_invoice: "in_upgrade")
    end
    stub_stripe(:get, "/invoices/in_upgrade") { upgrade_invoice }
    post "/subscription/plan", params: { plan: "pro" }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :payment_required
    assert_equal "upgrade_payment_failed", response.parsed_body.fetch("code")
    assert_equal "plus", @row.reload.plan

    # Sent again, the pending update refuses it before Stripe is asked.
    post "/subscription/plan", params: { plan: "pro" }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :conflict
    assert_requested update, times: 1

    # Once Stripe clears the expired pending update, a retry uses a fresh
    # idempotency key rather than replaying Stripe's 24-hour cache.
    @remote = remote("plus")
    post "/subscription/plan", params: { plan: "pro" }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :payment_required
    assert_equal 2, keys.uniq.size
  end

  test "a downgrade keeps Stripe's default proration, credited on the next payment" do
    @row.update!(plan: "pro")
    @remote = remote("pro")
    terms = review("plus")
    assert_equal false, terms.fetch("charged_now")
    sent = []
    stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      sent << stripe_form(request)
      @remote = sent.last.dig("items", "0", "price") == StripeStub::PRICES["plus"] ? remote("plus") : remote("starter")
    end
    call "confirm", { token: terms.fetch("token") }
    assert_response :success
    assert_equal "plus", @row.reload.plan

    @row.update!(plan: "pro")
    @remote = remote("pro")
    post "/subscription/plan", params: { plan: "starter" }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :success
    assert_equal "starter", @row.reload.plan
    assert_equal 2, sent.size
    sent.each do |form|
      assert_equal "create_prorations", form["proration_behavior"]
      assert_nil form["payment_behavior"]
    end
  end

  test "an admin's upgrade keeps next-invoice proration (FR-097)" do
    actor = "admin:#{SecureRandom.uuid}"
    quote = Billing::Changes.quote(@user, action: "change", plan: "pro", actor: actor)
    assert_equal false, quote.fetch("charged_now")
    form = nil
    stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      form = stripe_form(request)
      @remote = remote("pro")
    end
    assert_equal :changed, Billing::Changes.confirm(@user, token: quote.fetch("token"), actor: actor, action: "change", plan: "pro")
    assert_equal "create_prorations", form["proration_behavior"]
    assert_nil form["payment_behavior"]
    assert_equal "pro", @row.reload.plan
  end

  test "a switch that restarts renewal sends the restart with the upgrade, so a decline changes neither" do
    @row.update!(cancel_at_period_end: true)
    @remote = remote("plus", ending: true)
    terms = review("pro", operation: "switch")
    assert_equal true, terms.fetch("charged_now")
    stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      form = stripe_form(request)
      assert_equal %w[false always_invoice pending_if_incomplete], form.values_at("cancel_at_period_end", "proration_behavior", "payment_behavior")
      @remote = remote("plus", ending: true, pending: "pro", latest_invoice: "in_upgrade")
    end
    stub_stripe(:get, "/invoices/in_upgrade") { upgrade_invoice }
    call "confirm", { token: terms.fetch("token") }
    assert_response :payment_required
    assert @row.reload.cancel_at_period_end, "still ending: the restart waits with the upgrade"
    assert_equal "plus", @row.plan
  end

  test "an update event with the pending upgrade, arriving while the confirmation is in flight, switches nothing early" do
    terms = review("pro")
    pending = remote("plus", pending: "pro", latest_invoice: "in_upgrade")
    stub_stripe(:post, "/subscriptions/sub_test_1") { |request| @remote = declined(request) }
    stub_stripe(:get, "/invoices/in_upgrade") { upgrade_invoice }
    early = event("customer.subscription.updated", pending, previous: { latest_invoice: "in_renewal" })
    # Stripe's event of the update is handled after Stripe made it and
    # before the confirmation applies its answer.
    apply = Billing::Sync.method(:apply!)
    row = @row
    handled = plan_meanwhile = nil
    Billing::Sync.define_singleton_method(:apply!) do |*args, **options|
      if options[:source].to_s.start_with?("subscription-review-") && handled.nil?
        handled = Billing::Webhook.handle(Stripe::Event.construct_from(JSON.parse(early, symbolize_names: true)))
        plan_meanwhile = row.reload.plan
      end
      apply.call(*args, **options)
    end
    begin
      call "confirm", { token: terms.fetch("token") }
    ensure
      Billing::Sync.define_singleton_method(:apply!, apply)
    end
    assert_equal :handled, handled
    assert_equal "plus", plan_meanwhile, "the event switched nothing early"
    assert_response :payment_required
    assert_equal "plus", @row.reload.plan
    assert_not @row.payment_due?
    assert_empty BillingActivity.where(user: @user, kind: "plan_changed")

    # The same event delivered again changes nothing either.
    deliver early
    assert_response :ok
    assert_equal "plus", @row.reload.plan

    # Once the invoice is paid Stripe applies the update, once.
    @remote = remote("pro", latest_invoice: "in_upgrade")
    stub_stripe(:get, "/invoices/in_upgrade") { upgrade_invoice(status: "paid", intent: "succeeded") }
    applied = event("customer.subscription.updated", @remote,
      previous: { items: { data: [{ id: "si_test_1", price: { id: StripeStub::PRICES["plus"] } }] }, pending_update: pending[:pending_update] })
    2.times do
      deliver applied
      assert_response :ok
    end
    deliver event("invoice.paid", upgrade_invoice(status: "paid", intent: "succeeded"))
    assert_response :ok
    assert_equal "pro", @row.reload.plan
    assert_not @row.payment_due?
    assert_equal 1, BillingActivity.where(user: @user, kind: "plan_changed").count
  end

  test "a downgrade, or another upgrade, while an upgrade is pending is refused before Stripe is asked" do
    @remote = remote("plus", pending: "pro", latest_invoice: "in_upgrade")
    %w[starter pro].each do |plan|
      call "review", { operation: "change", plan: plan }
      assert_response :conflict
      post "/subscription/plan", params: { plan: plan }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
      assert_response :conflict
    end
    assert_not_requested :post, SUBSCRIPTION
    assert_not_requested :post, "#{StripeStub::API}/invoices/create_preview"
  end

  test "confirming an upgrade twice sends one request under the review's key, paid or not" do
    [remote("pro", latest_invoice: "in_upgrade"), remote("plus", pending: "pro", latest_invoice: "in_upgrade")].each do |answer|
      @remote = remote("plus")
      terms = review("pro")
      keys = []
      stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
        keys << request.headers["Idempotency-Key"]
        @remote = answer[:pending_update] ? declined(request) : answer
      end
      stub_stripe(:get, "/invoices/in_upgrade") { upgrade_invoice }
      call "confirm", { token: terms.fetch("token") }
      assert_response answer[:pending_update] ? :payment_required : :success
      call "confirm", { token: terms.fetch("token") }
      assert_response :conflict
      assert_equal 1, keys.size
      assert_match(/\Asubscription-review-/, keys.sole)
      @row.update!(plan: "plus")
    end

    # A confirmation whose answer was lost is sent again only under the
    # review's own key, which Stripe answers as it did the first time: a
    # request that never arrived is made once, and one Stripe made, which
    # left the upgrade pending, is not sent again.
    [false, true].each do |arrived|
      @remote = remote("plus")
      terms = review("pro")
      keys = []
      down = true
      stub_request(:post, SUBSCRIPTION).to_return do |request|
        keys << request.headers["Idempotency-Key"]
        @remote = declined(request) if arrived
        # The Stripe client's own retries are sent under the same key.
        raise Net::ReadTimeout if down

        stripe_json(@remote = declined(request))
      end
      call "confirm", { token: terms.fetch("token") }
      assert_response :bad_gateway
      down = false
      sent = keys.size
      call "confirm", { token: terms.fetch("token") }
      assert_response arrived ? :conflict : :payment_required
      assert_equal arrived ? sent : sent + 1, keys.size
      assert_equal ["subscription-review-#{SubscriptionReview.where(user: @user).order(:created_at).last.id}"], keys.uniq
    end
  end

  test "legacy cancel is refused while an upgrade is pending, without calling Stripe update" do
    @remote = remote("plus", pending: "pro", latest_invoice: "in_upgrade")
    post "/subscription/cancel", params: {}, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :conflict
    assert_equal "upgrade_pending", response.parsed_body.fetch("code")
    assert_not @row.reload.cancel_at_period_end
    assert_not_requested :post, SUBSCRIPTION
  end

  test "a transient Stripe error looking up the upgrade invoice still returns 402 and keeps the review consumed" do
    terms = review("pro")
    review_row = SubscriptionReview.where(user: @user).order(:created_at).last
    stub_stripe(:post, "/subscriptions/sub_test_1") { |request| @remote = declined(request) }
    stub_request(:get, %r{/v1/invoices/in_upgrade}).to_timeout

    call "confirm", { token: terms.fetch("token") }
    assert_response :payment_required
    assert_equal "upgrade_payment_failed", response.parsed_body.fetch("code")
    assert_nil response.parsed_body.fetch("invoice_url")
    assert_equal "plus", @row.reload.plan
    assert review_row.reload.consumed_at.present?, "review stays consumed after transaction commits"

    # Retrying the same token is refused cleanly rather than re-running.
    call "confirm", { token: terms.fetch("token") }
    assert_response :conflict
  end

  test "not_paid drops invoice_url when billing_reason, customer, or URL scheme is invalid" do
    [
      upgrade_invoice.merge(billing_reason: "subscription_cycle"),
      upgrade_invoice.merge(customer: "cus_other"),
      upgrade_invoice.merge(hosted_invoice_url: "http://invoice.stripe.com/i/acct_test/in_upgrade"),
      upgrade_invoice.merge(hosted_invoice_url: "https://u:p@invoice.stripe.com/i/x")
    ].each do |bad_invoice|
      @remote = remote("plus")
      terms = review("pro")
      stub_stripe(:post, "/subscriptions/sub_test_1") { |request| @remote = declined(request) }
      stub_stripe(:get, "/invoices/in_upgrade") { bad_invoice }
      call "confirm", { token: terms.fetch("token") }
      assert_response :payment_required
      assert_equal "upgrade_payment_failed", response.parsed_body.fetch("code")
      assert_nil response.parsed_body.fetch("invoice_url"), "bad invoice dropped: #{bad_invoice.slice(:billing_reason, :customer, :hosted_invoice_url)}"
    end
  end

  test "legacy plan change refuses non-unit quantity, metered prices, or mismatched currency/interval" do
    # Non-unit quantity
    @remote = remote("plus")
    @remote[:items][:data].first[:quantity] = 2
    post "/subscription/plan", params: { plan: "pro" }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :conflict

    # Metered source price
    @remote = remote("plus")
    @remote[:items][:data].first[:price][:recurring][:usage_type] = "metered"
    post "/subscription/plan", params: { plan: "pro" }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :conflict

    # Mismatched currency on source price
    @remote = remote("plus")
    @remote[:items][:data].first[:price][:currency] = "eur"
    post "/subscription/plan", params: { plan: "pro" }, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :conflict

    assert_not_requested :post, SUBSCRIPTION
  end

  test "mid-month proration-only upgrade receipts label the new plan for both subscription_item_details and invoice_item_details" do
    proration_invoice = ->(id, detail_key) do
      { id: id, object: "invoice", status: "paid", amount_paid: 4000, currency: "usd", customer: "cus_test_1",
        billing_reason: "subscription_update",
        created: Time.utc(2027, 1, 20).to_i, status_transitions: { paid_at: Time.utc(2027, 1, 20).to_i },
        hosted_invoice_url: "https://invoice.stripe.com/i/acct_test/#{id}",
        invoice_pdf: "https://pay.stripe.com/invoice/acct_test/#{id}/pdf",
        lines: { object: "list", has_more: false, data: [
          { id: "il_credit_#{id}", object: "line_item", amount: -1000, currency: "usd",
            parent: { type: detail_key.to_s, detail_key => { proration: true, subscription: "sub_test_1" } },
            pricing: { type: "price_details", price_details: { price: StripeStub::PRICES["plus"], product: "prod_test_1" } } },
          { id: "il_charge_#{id}", object: "line_item", amount: 5000, currency: "usd",
            parent: { type: detail_key.to_s, detail_key => { proration: true, subscription: "sub_test_1" } },
            pricing: { type: "price_details", price_details: { price: StripeStub::PRICES["pro"], product: "prod_test_1" } } }
        ] } }
    end
    stub_stripe(:get, "/invoices", { object: "list", has_more: false, url: "/v1/invoices", data: [
      proration_invoice.call("in_upg_sub", :subscription_item_details),
      proration_invoice.call("in_upg_inv", :invoice_item_details)
    ] })

    get "/subscription/receipts", headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :success
    receipts = response.parsed_body.fetch("receipts")
    assert_equal [%w[in_upg_sub pro], %w[in_upg_inv pro]], receipts.map { |r| [r["id"], r["plan"]] }
  end
end
