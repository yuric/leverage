require "test_helper"

class SubscriptionRenewalTest < ActionDispatch::IntegrationTest
  include StripeStub

  setup do
    @user = User.create!(email_address: "returning@example.test", password: "example secure passphrase", verified_at: Time.current)
    stub_stripe(:get, "/invoices", { object: "list", data: [], has_more: false })
    @token = UserSession.issue(@user, "native")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    @end = 20.days.from_now.change(usec: 0)
    @row = Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1",
      stripe_created_at: 10.days.ago, plan: "plus", status: "active", current_period_end: @end, cancel_at_period_end: true)
  end

  def remote(plan: "plus", ending: true, **kwargs)
    object = subscription_object(plan: plan, cancel_at_period_end: ending, period_end: @end, **kwargs)
    item = object[:items][:data].first
    item[:quantity] = 1
    item[:price].merge!(unit_amount: plan == "plus" ? 1400 : 10000, currency: "usd", recurring: { interval: "month", interval_count: 1 })
    object
  end

  def request_change(path, params = {})
    post "/subscription/#{path}", params: params, as: :json, headers: { "Authorization" => "Bearer #{@token}" }
  end

  test "review and resume the same grandfathered subscription only once" do
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_new_plus")
    stub_stripe(:get, "/subscriptions/sub_test_1", remote)
    request_change "review", { operation: "resume" }
    assert_response :success
    review = response.parsed_body.fetch("review")
    assert_equal 1400, review.fetch("amount_cents")
    assert_equal @end.utc.iso8601, review.fetch("period_ends_at")
    assert_equal true, review.fetch("restarts_renewal")
    assert_not_requested :post, "#{StripeStub::API}/subscriptions/sub_test_1"
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      form = stripe_form(request)
      assert_equal "false", form["cancel_at_period_end"]
      assert_nil form["items"]
      remote(ending: false)
    end
    request_change "confirm", { token: review.fetch("token") }
    assert_response :success
    assert_equal "active", response.parsed_body.dig("subscription", "status")
    request_change "confirm", { token: review.fetch("token") }
    assert_response :conflict
    assert_requested update, times: 1
  end

  test "quote binds a dated adjustment and switches and restarts in one update" do
    stub_stripe(:get, "/subscriptions/sub_test_1", remote)
    target = remote(plan: "pro")[:items][:data].first[:price]
    stub_stripe(:get, "/prices/price_test_pro", target.merge(active: true))
    date = nil
    stub_stripe(:post, "/invoices/create_preview") do |request|
      params = stripe_form(request).fetch("subscription_details", {})
      date = params.fetch("proration_date").to_i if params.key?("proration_date")
      preview_object.merge(lines: { data: [{ amount: 3500, currency: "usd", period: { start: date },
        parent: { subscription_item_details: { proration: true, subscription_item: "si_test_1" } } }], has_more: false })
    end
    request_change "review", { operation: "switch", plan: "pro" }
    assert_response :success
    review = response.parsed_body.fetch("review")
    assert_equal 3500, review["adjustment_cents"]
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      params = stripe_form(request)
      assert_equal "false", params["cancel_at_period_end"]
      assert_equal date.to_s, params["proration_date"]
      assert_equal "price_test_pro", params.dig("items", "0", "price")
      remote(plan: "pro", ending: false)
    end
    request_change "confirm", { token: review.fetch("token") }
    assert_response :success
    assert_requested update, times: 1
  end

  test "a newly unpaid, paused, custom-dated or expired subscription cannot resume" do
    [remote(status: "past_due"), remote.merge(pause_collection: { behavior: "void" }),
      remote(ending: false, cancel_at: @end - 1.day), remote(status: "canceled")].each do |obj|
      stub_stripe(:get, "/subscriptions/sub_test_1", obj)
      request_change "review", { operation: "resume" }
      assert_response :conflict
    end
    assert_not_requested :post, "#{StripeStub::API}/subscriptions/sub_test_1"
  end

  test "state and checkout reconcile a stale end before offering another checkout on the same customer" do
    @row.update!(current_period_end: 1.hour.ago)
    stub_stripe(:get, "/subscriptions/sub_test_1", remote(status: "canceled"))
    get "/subscription", headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :success
    assert_equal "none", response.parsed_body.dig("subscription", "status")
    @row.update!(status: "active", current_period_end: 1.hour.ago)
    stub_stripe(:post, "/checkout/sessions") do |request|
      assert_equal "cus_test_1", stripe_form(request)["customer"]
      checkout_object("cs_returning")
    end
    request_change "checkout", { plan: "starter" }
    assert_response :created
    assert_equal 1, StripeCustomer.count
  end

  test "a different actor, expired review, changed price or unsettled invoice cannot confirm" do
    stub_stripe(:get, "/subscriptions/sub_test_1", remote)
    quote = -> { Billing::Changes.quote(@user, actor: "customer:#{@user.id}", action: "resume").fetch("token") }
    confirm = ->(token) { Billing::Changes.confirm(@user, token: token, actor: "customer:#{@user.id}") }
    token = quote.call
    assert_equal :unavailable, Billing::Changes.confirm(@user, token: token, actor: "admin:#{@user.id}")
    assert_equal :unavailable, Billing::Changes.confirm(@user, token: token, actor: "customer:#{@user.id}", action: "grant")
    travel 16.minutes do
      assert_equal :unavailable, confirm.call(token)
    end

    token = quote.call
    changed = remote
    changed[:items][:data].first[:price][:unit_amount] += 100
    stub_stripe(:get, "/subscriptions/sub_test_1", changed)
    assert_equal :unavailable, confirm.call(token)
    assert_nil SubscriptionReview.find_by(id: token)

    token = quote.call
    stub_stripe(:get, "/invoices", { object: "list", data: [invoice_object], has_more: false })
    assert_equal :unavailable, confirm.call(token)
    assert_not_requested :post, "#{StripeStub::API}/subscriptions/sub_test_1"
  end

  test "grant requires an admin and a real upgrade and leaves renewal and the end date unchanged" do
    stub_stripe(:get, "/subscriptions/sub_test_1", remote)
    target = remote(plan: "pro")[:items][:data].first[:price]
    stub_stripe(:get, "/prices/price_test_pro", target.merge(active: true))
    assert_nil Billing::Changes.quote(@user, actor: "customer:#{@user.id}", action: "grant", plan: "pro")
    assert_nil Billing::Changes.quote(@user, actor: "admin:#{@user.id}", action: "resume")
    quote = Billing::Changes.quote(@user, actor: "admin:#{@user.id}", action: "grant", plan: "pro")
    assert_equal false, quote.fetch("restarts_renewal")
    stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      form = stripe_form(request)
      assert_nil form["cancel_at_period_end"]
      assert_equal "none", form["proration_behavior"]
      remote(plan: "pro")
    end
    assert_equal :changed, Billing::Changes.confirm(@user, token: quote.fetch("token"), actor: "admin:#{@user.id}")
    assert_equal [true, @end, "pro"], [@row.reload.ending?, @row.current_period_end, @row.plan]
  end

  test "a reviewed ordinary cancellation is available with purchases paused" do
    previous = ENV["BILLING_PURCHASE_ACCOUNTS"]
    ENV["BILLING_PURCHASE_ACCOUNTS"] = "none"
    stub_stripe(:get, "/subscriptions/sub_test_1", remote(ending: false))
    request_change "review", { operation: "resume" }
    assert_response :service_unavailable
    request_change "review", { operation: "cancel" }
    assert_response :success
    token = response.parsed_body.dig("review", "token")
    stub_stripe(:post, "/subscriptions/sub_test_1", remote)
    request_change "confirm", { token: token }
    assert_response :success
    assert @row.reload.ending?
  ensure
    ENV["BILLING_PURCHASE_ACCOUNTS"] = previous
  end

  test "a multipage preview counts just the proposed change even when pending adjustments share its second" do
    stub_stripe(:get, "/subscriptions/sub_test_1", remote)
    target = remote(plan: "pro")[:items][:data].first[:price]
    stub_stripe(:get, "/prices/price_test_pro", target.merge(active: true))
    listed = stub_stripe(:get, "/invoiceitems", { object: "list", data: [{ id: "ii_existing" }], has_more: false })
    date = nil
    stub_stripe(:post, "/invoices/create_preview") do |req|
      date = stripe_form(req).dig("subscription_details", "proration_date").to_i
      preview_object.merge(lines: { data: [], has_more: true })
    end
    pages = stub_stripe(:get, "/invoices/upcoming_in_test_1/lines") do |req|
      cursor = Rack::Utils.parse_query(req.uri.query)["starting_after"]
      amount, pending = cursor ? [450, "ii_proposed"] : [-200, "ii_existing"]
      { object: "list", url: "/v1/invoices/upcoming_in_test_1/lines", has_more: cursor.nil?, data: [
        { id: cursor ? "il_proposed" : "il_old", object: "line_item", amount: amount, currency: "usd", period: { start: date },
          parent: { subscription_item_details: { subscription_item: "si_test_1", proration: true, invoice_item: pending } } }
      ] }
    end
    request_change "review", { operation: "switch", plan: "pro" }
    assert_response :success
    assert_equal 450, response.parsed_body.dig("review", "adjustment_cents")
    assert_requested pages, times: 2
    assert_requested listed, times: 1
  end
end
