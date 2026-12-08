require "test_helper"
require_relative "../support/admin_browser"

# Who may start a purchase (BILLING_PURCHASE_ACCOUNTS): opening or
# reopening a Checkout and changing the plan from the app. Everything else
# about a subscription keeps working whatever the gate says.
class PurchaseGateTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  REFUSAL = { "error" => "Subscriptions are not available right now.", "code" => "purchases_paused" }.freeze

  setup do
    @saved_gate = ENV["BILLING_PURCHASE_ACCOUNTS"]
    ENV.delete("BILLING_PURCHASE_ACCOUNTS")
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
    @other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
  end

  teardown do
    @saved_gate.nil? ? ENV.delete("BILLING_PURCHASE_ACCOUNTS") : ENV["BILLING_PURCHASE_ACCOUNTS"] = @saved_gate
  end

  def gate(value)
    ENV["BILLING_PURCHASE_ACCOUNTS"] = value
  end

  def auth
    { "Authorization" => "Bearer #{@token}", "Accept" => "application/json" }
  end

  def json_post(path, body = {})
    post path, params: JSON.generate(body), headers: auth.merge("Content-Type" => "application/json")
  end

  def open_checkout
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", checkout_object("cs_test_1"))
    json_post "/subscription/checkout", { plan: "plus" }
  end

  def subscribe
    StripeCustomer.for(@user) || StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", current_period_end: Time.utc(2027, 1, 15))
  end

  def assert_refused
    assert_response :service_unavailable
    assert_equal REFUSAL, response.parsed_body
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "unset or empty, every account may open a Checkout" do
    [nil, "", "  "].each do |value|
      CheckoutAttempt.delete_all
      StripeCustomer.delete_all
      value.nil? ? ENV.delete("BILLING_PURCHASE_ACCOUNTS") : gate(value)
      open_checkout
      assert_response :created, value.inspect
      assert_equal "open", CheckoutAttempt.sole.status
    end
  end

  test "none refuses Checkout and a plan change without calling Stripe" do
    gate("none")
    open_checkout
    assert_refused
    assert_empty CheckoutAttempt.all

    subscribe
    json_post "/subscription/plan", { plan: "pro" }
    assert_refused
    # The plan already held is refused too: the whole call is a purchase.
    json_post "/subscription/plan", { plan: "plus" }
    assert_refused
    assert_equal "plus", Subscription.sole.plan
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "none refuses reopening a Checkout that was opened before the pause" do
    open_checkout
    assert_response :created
    gate("none")
    open_checkout
    assert_refused
    assert_requested :post, "#{StripeStub::API}/checkout/sessions", times: 1
    assert_not_requested :get, %r{/checkout/sessions/}
  end

  test "a list admits only the accounts it names" do
    gate("#{@other.id}, #{@user.id.upcase}")
    open_checkout
    assert_response :created

    CheckoutAttempt.delete_all
    gate(@other.id)
    open_checkout
    assert_refused
    assert_empty CheckoutAttempt.all

    subscribe
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    stub_stripe(:post, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))
    json_post "/subscription/plan", { plan: "pro" }
    assert_refused
    gate(@user.id)
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :success
    assert_equal "pro", Subscription.sole.plan
  end

  test "a malformed value refuses every account, even one it names" do
    [
      "nobody", "NONE", "none,#{@user.id}", "#{@user.id},", ",#{@user.id}", "#{@user.id};#{@other.id}",
      @user.id.delete("-"), "#{@user.id}x", "'#{@user.id}'"
    ].each do |value|
      gate(value)
      open_checkout
      assert_refused
    end
    assert_empty CheckoutAttempt.all
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "a malformed value is named in one log line, without the value, and a good one logs nothing" do
    { "none" => nil, "" => nil, @user.id => nil, "#{@user.id}, #{@other.id}" => nil }.each_key do |value|
      gate(value)
      assert_nil Billing.purchase_gate_problem, value
    end
    gate("#{@user.id},not-an-id")
    problem = Billing.purchase_gate_problem
    assert_match(/not an account UUID/, problem)
    assert_no_match(/not-an-id|#{@user.id}/, problem)

    log = StringIO.new
    Billing.log_purchase_gate(ActiveSupport::Logger.new(log))
    assert_equal 1, log.string.lines.size
    assert_match(/BILLING_PURCHASE_ACCOUNTS .*no account may start a purchase/, log.string)
    gate(@user.id)
    log = StringIO.new
    Billing.log_purchase_gate(ActiveSupport::Logger.new(log))
    assert_empty log.string
  end

  test "with billing off the answer stays billing off's" do
    gate("none")
    ENV.delete("STRIPE_SECRET_KEY")
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :service_unavailable
    assert_equal({ "error" => "Subscriptions are not available yet." }, response.parsed_body)
  end

  test "under none the plans, the state read, receipts, the portal, cancel and closing a Checkout still work" do
    open_checkout
    assert_response :created
    gate("none")

    get "/subscription/plans"
    assert_response :success
    assert_includes response.parsed_body.fetch("plans").pluck("key"), "plus"

    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    stub_stripe(:post, "/checkout/sessions/cs_test_1/expire", checkout_object("cs_test_1", status: "expired"))
    delete "/subscription/checkout", headers: auth
    assert_response :no_content
    assert_equal "expired", CheckoutAttempt.sole.status

    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", current_period_end: Time.utc(2027, 1, 15))
    get "/subscription", headers: auth
    assert_response :success
    assert_equal "plus", response.parsed_body.dig("subscription", "plan")

    stub_stripe(:get, "/invoices", { object: "list", has_more: false, url: "/v1/invoices", data: [paid_invoice("in_test_1")] })
    get "/subscription/receipts", headers: auth
    assert_response :success
    assert_equal ["in_test_1"], response.parsed_body.fetch("receipts").pluck("id")

    stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", object: "billing_portal.session",
      url: "https://billing.stripe.com/p/session/test_1" })
    json_post "/subscription/portal", { flow: "payment_method_update" }
    assert_response :created

    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    stub_stripe(:post, "/subscriptions/sub_test_1", subscription_object(cancel_at_period_end: true))
    json_post "/subscription/cancel"
    assert_response :success
    assert_equal "cancelled", response.parsed_body.dig("subscription", "status")
  end

  test "under none the webhook still records a completed Checkout" do
    gate("none")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1", expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))

    deliver event_payload("checkout.session.completed", { id: "cs_test_1", object: "checkout.session" })
    assert_response :ok
    assert_equal "complete", CheckoutAttempt.sole.status
    assert_equal ["active", "pro"], [Subscription.sole.status, Subscription.sole.plan]
  end

  test "under none an admin still changes a subscriber's plan" do
    gate("none")
    subscribe
    admin = account("operator@example.test", role: "admin")
    sign_in(admin)
    path = "/admin/users/#{@user.id}/change_plan"
    stub_stripe(:get, "/prices/price_test_pro", { id: "price_test_pro", object: "price", unit_amount: 10_000,
      currency: "usd", recurring: { interval: "month", interval_count: 1 } })
    source = subscription_object
    source[:items][:data].first[:price].merge!(unit_amount: 2000, currency: "usd", recurring: { interval: "month", interval_count: 1 })
    stub_stripe(:get, "/subscriptions/sub_test_1", source)
    stub_stripe(:post, "/invoices/create_preview") do |request|
      date = stripe_form(request).dig("subscription_details", "proration_date").to_i
      preview_object.merge(lines: { has_more: false, data: [{ amount: 8000, currency: "usd", period: { start: date },
        parent: { subscription_item_details: { proration: true, subscription_item: "si_test_1" } } }] })
    end
    admin_post path, plan: "pro"
    assert_response :success
    approval = css_select("input[name=confirmation]").sole["value"]
    stub_stripe(:post, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))

    admin_patch path, plan: "pro", confirmation: approval
    assert_response :redirect
    assert_equal "pro", Subscription.sole.plan
  end
end
