require "test_helper"

# The app's billing calls (ADR 0023, FR-009 to FR-015, FR-021 to FR-023),
# with Stripe stubbed at the HTTP layer.
class SubscriptionsTest < ActionDispatch::IntegrationTest
  include StripeStub

  PORTAL = "#{StripeStub::API}/billing_portal/sessions".freeze

  setup do
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
  end

  def auth(token = @token)
    { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def json_post(path, body = {}, token: @token)
    post path, params: JSON.generate(body), headers: auth(token).merge("Content-Type" => "application/json")
  end

  def stub_checkout_creation(session_id = "cs_test_1")
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", checkout_object(session_id))
  end

  def bind_customer
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
  end

  def subscribe(**attributes)
    bind_customer
    Subscription.create!({ user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", current_period_end: Time.utc(2027, 1, 15, 10, 30, 0) }.merge(attributes))
  end

  test "checkout opens a monthly subscription session for each plan with automatic tax and an idempotency key" do
    StripeStub::PRICES.each_key do |plan|
      CheckoutAttempt.delete_all
      StripeCustomer.delete_all
      WebMock.reset!
      customers = stub_stripe(:post, "/customers", customer_object)
      stub_stripe(:post, "/checkout/sessions", checkout_object("cs_test_#{plan}"))

      json_post "/subscription/checkout", { plan: plan }
      assert_response :created
      body = response.parsed_body.fetch("checkout")
      assert_equal "https://checkout.stripe.com/c/pay/cs_test_#{plan}", body.fetch("url")
      assert_equal plan, body.fetch("plan")
      assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/, body.fetch("expires_at"))

      attempt = CheckoutAttempt.sole
      assert_requested customers, times: 1
      assert_requested(:post, "#{StripeStub::API}/customers",
        headers: { "Idempotency-Key" => "customer-#{@user.id}-test" }) do |request|
        stripe_form(request) == { "email" => @user.email_address, "metadata" => { "leverage_account_id" => @user.id } }
      end
      assert_requested(:post, "#{StripeStub::API}/checkout/sessions", headers: { "Idempotency-Key" => "checkout-attempt-#{attempt.id}-create" }) do |request|
        form = stripe_form(request)
        form["mode"] == "subscription" && form["customer"] == "cus_test_1" &&
          form["line_items"] == { "0" => { "price" => StripeStub::PRICES[plan], "quantity" => "1" } } &&
          form["automatic_tax"] == { "enabled" => "true" } && form["customer_update"] == { "address" => "auto" } && form["client_reference_id"] == @user.id &&
          form["success_url"] == "https://accounts.example.test/subscription/return" &&
          form["cancel_url"] == "https://accounts.example.test/subscription/return"
      end
      assert_equal ["open", plan, "cs_test_#{plan}"], [attempt.status, attempt.plan, attempt.stripe_session_id]
    end
  end

  test "choosing the same plan twice reopens the open session instead of creating another" do
    stub_checkout_creation
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    retrieve = stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_requested :post, "#{StripeStub::API}/checkout/sessions", times: 1
    assert_requested :post, "#{StripeStub::API}/customers", times: 1
    assert_requested retrieve, times: 1
    assert_equal 1, CheckoutAttempt.count
  end

  test "choosing another plan expires the open session first" do
    stub_checkout_creation
    json_post "/subscription/checkout", { plan: "plus" }
    first = CheckoutAttempt.sole
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    expire = stub_stripe(:post, "/checkout/sessions/cs_test_1/expire", checkout_object("cs_test_1", status: "expired"))
    WebMock::RequestRegistry.instance.reset!
    stub_stripe(:post, "/checkout/sessions", checkout_object("cs_test_2", plan: "pro"))

    json_post "/subscription/checkout", { plan: "pro" }
    assert_response :created
    assert_requested expire, headers: { "Idempotency-Key" => "checkout-attempt-#{first.id}-expire" }
    assert_equal "expired", first.reload.status
    assert_equal %w[pro open], CheckoutAttempt.where.not(id: first.id).sole.then { |a| [a.plan, a.status] }
  end

  test "a completion that wins the race with Cancel is kept" do
    stub_checkout_creation
    json_post "/subscription/checkout", { plan: "plus" }
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)

    delete "/subscription/checkout", headers: auth
    assert_response :no_content
    assert_not_requested :post, "#{StripeStub::API}/checkout/sessions/cs_test_1/expire"
    assert_equal "complete", CheckoutAttempt.sole.status
    get "/subscription", headers: auth
    assert_equal "active", response.parsed_body.dig("subscription", "status")
  end

  test "cancel expires the open session" do
    stub_checkout_creation
    json_post "/subscription/checkout", { plan: "starter" }
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    expire = stub_stripe(:post, "/checkout/sessions/cs_test_1/expire", checkout_object("cs_test_1", status: "expired"))

    delete "/subscription/checkout", headers: auth
    assert_response :no_content
    assert_requested expire, times: 1
    assert_equal "expired", CheckoutAttempt.sole.status
    delete "/subscription/checkout", headers: auth
    assert_response :no_content
    assert_requested expire, times: 1
  end

  test "checkout is refused while a subscription has not ended, and for an unknown plan" do
    subscribe
    json_post "/subscription/checkout", { plan: "pro" }
    assert_response :conflict
    json_post "/subscription/checkout", { plan: "enterprise" }
    assert_response :unprocessable_entity
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "checkout accepts a plan an admin added and refuses a retired or unknown one" do
    Plan.create!(key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month",
      support: "Email support", position: 4, stripe_price_id: "price_test_team")
    Plan.find_by!(key: "starter").update!(offered: false)
    ["starter", "enterprise", "", { "key" => "pro" }].each do |plan|
      json_post "/subscription/checkout", { plan: plan }
      assert_response :unprocessable_entity
      assert_equal "Choose one of the plans.", response.parsed_body["error"]
    end
    assert_not_requested :any, /api\.stripe\.com/
    stub_stripe(:post, "/customers", customer_object)
    create = stub_stripe(:post, "/checkout/sessions") do |request|
      assert_equal "price_test_team", stripe_form(request).dig("line_items", "0", "price")
      checkout_object("cs_test_1", plan: "team")
    end
    json_post "/subscription/checkout", { plan: "team" }
    assert_response :created
    assert_requested create, times: 1
    assert_equal "team", CheckoutAttempt.sole.plan
  end

  test "the portal opens for the bound customer, at a flow when asked" do
    subscribe
    stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", object: "billing_portal.session",
      url: "https://billing.stripe.com/p/session/test_1" })

    json_post "/subscription/portal"
    assert_response :created
    assert_equal "https://billing.stripe.com/p/session/test_1", response.parsed_body.dig("portal", "url")
    json_post "/subscription/portal", { flow: "payment_method_update" }
    json_post "/subscription/portal", { flow: "subscription_cancel" }
    assert_response :created

    assert_requested(:post, PORTAL, times: 3) { |request| request.headers["Idempotency-Key"].to_s.start_with?("portal-") }
    assert_requested(:post, PORTAL) do |request|
      form = stripe_form(request)
      form["customer"] == "cus_test_1" && form["return_url"] == "https://accounts.example.test/subscription/return" && !form.key?("flow_data")
    end
    assert_requested(:post, PORTAL) { |request| stripe_form(request)["flow_data"] == { "type" => "payment_method_update" } }
    assert_requested(:post, PORTAL) do |request|
      stripe_form(request)["flow_data"] == { "type" => "subscription_cancel", "subscription_cancel" => { "subscription" => "sub_test_1" } }
    end
  end

  test "each new portal session rechecks the active classic grant against the effective configuration" do
    term_end = 1.week.from_now
    row = subscribe(grant_funded_plan: "starter", grant_ends_at: term_end, current_period_end: term_end)
    request = stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", url: "https://billing.stripe.com/p/test" })
    json_post "/subscription/portal"
    assert_response :created
    unsafe_config = { active: true, features: { subscription_update: { enabled: true,
      default_allowed_updates: ["price"], proration_behavior: "create_prorations" }, subscription_cancel: { enabled: false } } }
    stub_stripe(:get, "/billing_portal/configurations", { object: "list", data: [unsafe_config], has_more: false })
    [nil, *Billing::Portal::FLOWS].each do |flow|
      json_post "/subscription/portal", { flow: flow }
      assert_response :conflict
      assert_equal "portal_unavailable_during_grant", response.parsed_body.fetch("code")
      assert_nil response.parsed_body["portal"]
    end
    assert_requested request, times: 1
    # Flexible and ordinary subscriptions do not carry a classic grant marker.
    row.update!(grant_funded_plan: nil, grant_ends_at: nil)
    json_post "/subscription/portal", { flow: "payment_method_update" }
    assert_response :created
    assert_requested request, times: 2

    # Reconcile a stale grant before opening receipts on the portal home.
    row.update!(grant_funded_plan: "starter", grant_ends_at: 2.hours.ago, current_period_end: 2.hours.ago)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(status: "canceled"))
    json_post "/subscription/portal"
    assert_response :created
    assert_predicate row.reload, :ended?
    assert_requested request, times: 3
  end

  test "the portal needs a bound customer, and a subscription for its subscription flows" do
    json_post "/subscription/portal"
    assert_response :conflict
    bind_customer
    json_post "/subscription/portal", { flow: "subscription_update" }
    assert_response :conflict
    json_post "/subscription/portal", { flow: "refund" }
    assert_response :unprocessable_entity
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "the state read answers none without a subscription and the Mac's shape with one" do
    get "/subscription", headers: auth
    assert_response :success
    assert_equal({ "subscription" => { "status" => "none" } }, response.parsed_body)

    row = subscribe(payment_method_kind: "card", card_brand: "visa", card_last4: "4242", card_exp_month: 12, card_exp_year: 2030)
    get "/subscription", headers: auth
    assert_equal({ "status" => "active", "plan" => "plus", "renews_on" => "2027-01-15T10:30:00Z",
      "payment_method" => { "kind" => "card", "brand" => "visa", "last4" => "4242", "exp_month" => 12, "exp_year" => 2030 } },
      response.parsed_body.fetch("subscription"))

    row.update!(cancel_at_period_end: true)
    get "/subscription", headers: auth
    assert_equal({ "status" => "cancelled", "plan" => "plus", "ends_on" => "2027-01-15T10:30:00Z" },
      response.parsed_body.fetch("subscription").except("payment_method"))

    row.update!(failed_invoice_id: "in_test_1", failed_amount_cents: 2000, first_failed_at: Time.utc(2026, 12, 15, 8, 0, 0),
      payment_due_by: Time.utc(2026, 12, 29, 8, 0, 0))
    get "/subscription", headers: auth
    assert_equal({ "status" => "payment_due", "payment_due" => { "plan" => "plus", "amount_cents" => 2000,
      "declined_on" => "2026-12-15T08:00:00Z", "pay_by" => "2026-12-29T08:00:00Z", "period_ends_on" => "2027-01-15T10:30:00Z" } },
      response.parsed_body.fetch("subscription").except("payment_method"))

    row.update!(status: "canceled")
    get "/subscription", headers: auth
    assert_equal({ "status" => "none" }, response.parsed_body.fetch("subscription"))
  end

  test "another owner's subscription is never read" do
    subscribe
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    get "/subscription", headers: auth(UserSession.issue(other, "native"))
    assert_equal({ "status" => "none" }, response.parsed_body.fetch("subscription"))
  end

  test "an unverified account, a revoked or browser session and no credential are refused" do
    unverified = User.create!(email_address: "unverified@example.test", password: "example secure passphrase")
    browser = UserSession.issue(@user, "browser")
    revoked = UserSession.issue(@user, "native")
    delete "/session", headers: { "Authorization" => "Bearer #{revoked}" }
    assert_response :no_content

    [UserSession.issue(unverified, "native"), browser, revoked, "", "lwg_not-a-session"].each do |token|
      get "/subscription", headers: auth(token)
      assert_response :unauthorized
      json_post "/subscription/checkout", { plan: "plus" }, token: token
      assert_response :unauthorized
      json_post "/subscription/portal", {}, token: token
      assert_response :unauthorized
      delete "/subscription/checkout", headers: auth(token)
      assert_response :unauthorized
    end
    @user.update!(disabled_at: Time.current)
    get "/subscription", headers: auth
    assert_response :unauthorized
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "without Stripe configured the billing calls answer 503 and the read still works" do
    ENV.delete("STRIPE_SECRET_KEY")
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :service_unavailable
    json_post "/subscription/portal"
    assert_response :service_unavailable
    get "/subscription", headers: auth
    assert_response :success
  end

  test "a Stripe failure answers 502 and leaves no open attempt" do
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", { error: { type: "invalid_request_error", message: "No such price" } }, status: 400)
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :bad_gateway
    assert_equal 0, CheckoutAttempt.count
  end

  test "the return page tells the owner to go back to the app" do
    get "/subscription/return"
    assert_response :success
    assert_includes response.body, "return to Leverage"
  end
end
