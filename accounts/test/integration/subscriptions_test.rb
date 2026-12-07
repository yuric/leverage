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

  # Stripe answers the next portal session with this error and status.
  def portal_refusal(error, status)
    WebMock.reset!
    stub_stripe(:get, "/billing_portal/configurations", { object: "list", has_more: false, data: [{ id: "bpc_test",
      object: "billing_portal.configuration", active: true, features: { customer_update: { enabled: false } } }] })
    stub_stripe(:post, "/billing_portal/sessions", { error: error }, status: status)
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
      assert_equal 0, CheckoutRequest.count
      assert_requested customers, times: 1
      assert_requested(:post, "#{StripeStub::API}/customers",
        headers: { "Idempotency-Key" => "customer-#{@user.id}-test" }) do |request|
        stripe_form(request) == { "email" => @user.email_address, "metadata" => { "leverage_account_id" => @user.id } }
      end
      assert_requested(:post, "#{StripeStub::API}/checkout/sessions") do |request|
        form = stripe_form(request)
        # The key is the Checkout request's, which the session also names.
        request.headers["Idempotency-Key"] == "checkout-request-#{form.dig('metadata', 'leverage_checkout_request')}" &&
          form["metadata"].except("leverage_checkout_request") == { "leverage_account_id" => @user.id, "plan" => plan } &&
          form["subscription_data"] == { "metadata" => { "leverage_account_id" => @user.id, "plan" => plan } } &&
          form["mode"] == "subscription" && form["customer"] == "cus_test_1" &&
          form["line_items"] == { "0" => { "price" => StripeStub::PRICES[plan], "quantity" => "1" } } &&
          form["automatic_tax"] == { "enabled" => "true" } && form["customer_update"] == { "address" => "auto" } && form["client_reference_id"] == @user.id &&
          form["success_url"] == "https://accounts.example.test/subscription/return" &&
          form["cancel_url"] == "https://accounts.example.test/subscription/return"
      end
      assert_equal ["open", plan, "cs_test_#{plan}"], [attempt.status, attempt.plan, attempt.stripe_session_id]
    end
  end

  test "checkout limits the methods to card and Link with allowed_payment_method_types, which the pinned API version accepts" do
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", checkout_object("cs_test_1"))

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_requested(:post, "#{StripeStub::API}/checkout/sessions") do |request|
      form = stripe_form(request)
      form["allowed_payment_method_types"] == { "0" => "card", "1" => "link" } &&
        !form.key?("payment_method_types") && !form.key?("payment_method_configuration")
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
    unsafe_config = { active: true, features: { customer_update: { enabled: false }, subscription_update: { enabled: true,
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

  test "a portal flow Stripe refuses answers 422 portal_flow_unavailable, not that Stripe could not be reached" do
    subscribe
    refusal = { error: { type: "invalid_request_error",
      message: "The subscription update feature in the portal configuration is disabled." } }
    stub_stripe(:post, "/billing_portal/sessions", refusal, status: 400)

    json_post "/subscription/portal", { flow: "subscription_update" }
    assert_response :unprocessable_entity
    assert_equal "portal_flow_unavailable", response.parsed_body.fetch("code")
    assert_equal "That billing portal page is not available. Open the billing portal without it.", response.parsed_body.fetch("error")
    assert_nil response.parsed_body["portal"]
  end

  test "a refusal that is not a flow refusal still answers 502" do
    subscribe
    invalid = { error: { type: "invalid_request_error", message: "The flow is switched off." } }
    missing = { error: { type: "invalid_request_error", code: "resource_missing", param: "customer", message: "No such customer" } }
    cases = [
      ["no flow refused with a 400", nil, invalid, 400],
      ["payment_method_update refused with a 400", "payment_method_update", invalid, 400],
      ["a 404 resource_missing at a flow", "subscription_cancel", missing, 404],
      ["a bad configuration param at a flow", "subscription_cancel",
        { error: { type: "invalid_request_error", param: "configuration", message: "Invalid configuration" } }, 400]
    ]
    cases.each do |label, flow, body, status|
      WebMock.reset!
      stub_stripe(:get, "/billing_portal/configurations", { object: "list", has_more: false, data: [{ id: "bpc_test",
        object: "billing_portal.configuration", active: true, features: { customer_update: { enabled: false } } }] })
      stub_stripe(:post, "/billing_portal/sessions", body, status: status)
      json_post "/subscription/portal", flow ? { flow: flow } : {}
      assert_response :bad_gateway, label
      assert_equal({ "error" => "Stripe could not be reached. Try again." }, response.parsed_body, label)
    end
  end

  test "a subscription flow Stripe refuses with a 400 at the flow, or at no parameter, answers 422" do
    subscribe
    [
      ["subscription_cancel with no param", "subscription_cancel", nil],
      ["subscription_cancel at the flow's own param", "subscription_cancel", "flow_data[subscription_cancel][subscription]"],
      ["subscription_update at the flow type", "subscription_update", "flow_data[type]"]
    ].each do |label, flow, param|
      portal_refusal({ type: "invalid_request_error", param: param, message: "This flow is disabled." }.compact, 400)
      json_post "/subscription/portal", { flow: flow }
      assert_response :unprocessable_entity, label
      assert_equal "portal_flow_unavailable", response.parsed_body.fetch("code"), label
    end
  end

  # Each case fails one condition of a flow refusal and meets the others.
  test "a subscription flow's error that is not a 400 at the flow still answers 502" do
    subscribe
    [
      ["a 404 resource_missing with no param", { code: "resource_missing" }, 404],
      ["a 404 with no code and no param", {}, 404],
      ["a 400 resource_missing with no param", { code: "resource_missing" }, 400],
      ["a 400 at customer with no code", { param: "customer" }, 400],
      ["a 400 at return_url", { param: "return_url" }, 400]
    ].each do |label, detail, status|
      %w[subscription_update subscription_cancel].each do |flow|
        portal_refusal({ type: "invalid_request_error", message: "Refused." }.merge(detail), status)
        json_post "/subscription/portal", { flow: flow }
        assert_response :bad_gateway, "#{label}, #{flow}"
        assert_equal({ "error" => "Stripe could not be reached. Try again." }, response.parsed_body, "#{label}, #{flow}")
      end
    end
  end

  # Only the session's own call can be a flow refusal.
  test "a 400 with no param from the configuration read at a subscription flow answers 502" do
    subscribe
    %w[subscription_update subscription_cancel].each do |flow|
      WebMock.reset!
      stub_stripe(:get, "/billing_portal/configurations", { error: { type: "invalid_request_error", message: "Refused." } }, status: 400)
      session = stub_stripe(:post, "/billing_portal/sessions", { url: "https://billing.stripe.test/session" })
      json_post "/subscription/portal", { flow: flow }
      assert_response :bad_gateway, flow
      assert_equal({ "error" => "Stripe could not be reached. Try again." }, response.parsed_body, flow)
      assert_not_requested session
    end
  end

  test "a portal configuration that cannot be read during the grant check answers 502" do
    term_end = 1.week.from_now
    subscribe(grant_funded_plan: "starter", grant_ends_at: term_end, current_period_end: term_end)
    saved = ENV["STRIPE_PORTAL_CONFIGURATION"]
    ENV["STRIPE_PORTAL_CONFIGURATION"] = "bpc_missing"
    stub_stripe(:get, "/billing_portal/configurations/bpc_missing",
      { error: { type: "invalid_request_error", code: "resource_missing", param: "id", message: "No such configuration" } }, status: 404)
    json_post "/subscription/portal", { flow: "subscription_update" }
    assert_response :bad_gateway
    assert_equal({ "error" => "Stripe could not be reached. Try again." }, response.parsed_body)
  ensure
    saved.nil? ? ENV.delete("STRIPE_PORTAL_CONFIGURATION") : ENV["STRIPE_PORTAL_CONFIGURATION"] = saved
  end

  test "a portal call that Stripe cannot answer, or rate-limits, still answers 502" do
    subscribe
    [[{ error: { type: "api_error", message: "Try later" } }, 500], [{ error: { type: "rate_limit", message: "Slow down" } }, 429]].each do |body, status|
      WebMock.reset!
      stub_stripe(:get, "/billing_portal/configurations", { object: "list", has_more: false, data: [{ id: "bpc_test",
        object: "billing_portal.configuration", active: true, features: { customer_update: { enabled: false } } }] })
      stub_stripe(:post, "/billing_portal/sessions", body, status: status)
      json_post "/subscription/portal", { flow: "payment_method_update" }
      assert_response :bad_gateway
      assert_equal({ "error" => "Stripe could not be reached. Try again." }, response.parsed_body)
    end
  end

  # The account's email is the Customer's (FR-022), and Stripe tells the
  # service of no email change made in the portal. A configuration that
  # allows one is warned of once per process; the portal still opens, so
  # the owner can always update the payment method.
  test "a portal configuration that lets the customer change their email is warned of once and still opens" do
    subscribe
    Billing::Portal.forget_email_warning
    request = stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", url: "https://billing.stripe.com/p/test" })
    email_config = ->(enabled, allowed) { { id: "bpc_test", object: "billing_portal.configuration", active: true, features: {
      customer_update: { enabled: enabled, allowed_updates: allowed }, subscription_update: { enabled: false },
      subscription_cancel: { enabled: true, mode: "at_period_end" } } } }
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    begin
      # Email off, or customer updates off altogether: no warning.
      stub_stripe(:get, "/billing_portal/configurations", { object: "list", has_more: false, data: [email_config.(true, %w[address])] })
      json_post "/subscription/portal"
      assert_response :created
      stub_stripe(:get, "/billing_portal/configurations", { object: "list", has_more: false, data: [email_config.(false, %w[email])] })
      json_post "/subscription/portal"
      assert_response :created
      assert_not_includes io.string, Billing::Portal::EMAIL_UPDATES_WARNING

      stub_stripe(:get, "/billing_portal/configurations", { object: "list", has_more: false,
        data: [email_config.(true, %w[name email address phone])] })
      [nil, *Billing::Portal::FLOWS].each do |flow|
        json_post "/subscription/portal", { flow: flow }
        assert_response :created
        assert_equal "https://billing.stripe.com/p/test", response.parsed_body.dig("portal", "url")
      end
      assert_equal 1, io.string.scan(Billing::Portal::EMAIL_UPDATES_WARNING).size

      # A configuration the service names, read by its id, that does not
      # say opens too, and the process has already warned.
      @saved_environment["STRIPE_PORTAL_CONFIGURATION"] = ENV["STRIPE_PORTAL_CONFIGURATION"]
      ENV["STRIPE_PORTAL_CONFIGURATION"] = "bpc_named"
      named = stub_stripe(:get, "/billing_portal/configurations/bpc_named", { id: "bpc_named",
        object: "billing_portal.configuration", active: true, features: {} })
      json_post "/subscription/portal"
      assert_response :created
      assert_requested named, times: 1
      assert_equal 1, io.string.scan(Billing::Portal::EMAIL_UPDATES_WARNING).size

      # The warning names the setting to turn off.
      assert_match(/email updates/, Billing::Portal::EMAIL_UPDATES_WARNING)
      assert_requested request, times: 7
    ensure
      Rails.logger.stop_broadcasting_to(logger)
      Billing::Portal.forget_email_warning
    end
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

    row.update!(failed_invoice_id: "in_test_1", failed_amount_cents: 2000, failed_currency: "usd", first_failed_at: Time.utc(2026, 12, 15, 8, 0, 0),
      payment_due_by: Time.utc(2026, 12, 29, 8, 0, 0))
    # The payment due has the read ask Stripe again; the invoice is still open.
    stub_subscription_list
    stub_stripe(:get, "/invoices/in_test_1", invoice_object)
    get "/subscription", headers: auth
    assert_equal({ "status" => "payment_due", "payment_due" => { "plan" => "plus", "invoice_id" => "in_test_1", "amount_cents" => 2000,
      "currency" => "usd", "declined_on" => "2026-12-15T08:00:00Z", "pay_by" => "2026-12-29T08:00:00Z", "period_ends_on" => "2027-01-15T10:30:00Z" } },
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

  test "an admin's native session is an ordinary owner of its own subscription and no one else's" do
    subscribe
    admin = User.create!(email_address: "operator@example.test", password: "example secure passphrase", verified_at: Time.current, role: "admin")
    token = UserSession.issue(admin, "native")
    get "/subscription", headers: auth(token)
    assert_response :success
    assert_equal({ "status" => "none" }, response.parsed_body.fetch("subscription"))
    get "/subscription", params: { account: @user.id, user_id: @user.id }, headers: auth(token)
    assert_equal({ "status" => "none" }, response.parsed_body.fetch("subscription"))
    get "/admin", headers: { "Authorization" => "Bearer #{token}" }
    assert_response :not_acceptable
    get "/subscription", headers: auth
    assert_equal ["active", "plus"], response.parsed_body.fetch("subscription").values_at("status", "plan")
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
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :service_unavailable
    json_post "/subscription/cancel"
    assert_response :service_unavailable
    delete "/subscription/checkout", headers: auth
    assert_response :service_unavailable
    assert_not_requested :any, /stripe\.com/
    get "/subscription", headers: auth
    assert_response :success
  end

  test "a reviewed read whose snapshot stays stale serves the saved row instead of failing" do
    subscribe(started_at: nil)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    original = Billing::Sync.method(:subscription!)
    begin
      Billing::Sync.define_singleton_method(:subscription!) { |*, **| raise Billing::Sync::Stale, "made-up conflict" }
      get "/subscription", headers: auth.merge("X-Leverage-Billing-Review" => "1")
    ensure
      Billing::Sync.define_singleton_method(:subscription!, original)
    end
    assert_response :success
    assert_equal "active", response.parsed_body.fetch("subscription").fetch("status")
  end

  test "a Checkout Stripe refuses answers 502 and leaves nothing open, once Stripe lists no session of it" do
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", { error: { type: "invalid_request_error", message: "No such price" } }, status: 400)
    listed = stub_stripe(:get, "/checkout/sessions", { object: "list", data: [], has_more: false, url: "/v1/checkout/sessions" })
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :bad_gateway
    assert_requested listed, times: 1
    assert_equal [0, 0], [CheckoutAttempt.count, CheckoutRequest.count]
  end

  test "a Checkout Stripe refuses stays asked for while Stripe cannot say whether it holds a session of it" do
    stub_stripe(:post, "/customers", customer_object)
    stub_stripe(:post, "/checkout/sessions", { error: { type: "invalid_request_error", message: "No such price" } }, status: 400)
    stub_stripe(:get, "/checkout/sessions", { error: { type: "api_error", message: "made-up outage" } }, status: 500)
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :bad_gateway
    assert_equal [0, 1], [CheckoutAttempt.count, CheckoutRequest.count]
  end

  test "a Checkout whose reply Stripe lost is created again with the same key, so Stripe answers the one session" do
    stub_stripe(:post, "/customers", customer_object)
    create = stub_request(:post, "#{StripeStub::API}/checkout/sessions").to_timeout
      .then.to_return(stripe_json(checkout_object("cs_test_1")))

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_requested create, times: 2
    keys = []
    assert_requested(:post, "#{StripeStub::API}/checkout/sessions", times: 2) { |request| keys << request.headers["Idempotency-Key"] }
    assert_equal 1, keys.uniq.size
    assert_match(/\Acheckout-request-\h{8}(-\h{4}){3}-\h{12}\z/, keys.first)
  end

  # Every reply to the first app request is lost after Stripe created the
  # session, and its list cannot be read either, so the request answers
  # 502 with its Checkout request kept.
  def lose_a_checkout(plan = "plus")
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.before_answer = -> { raise Net::ReadTimeout }
    stripe_sessions.list_failure = Net::ReadTimeout
    json_post "/subscription/checkout", { plan: plan }
    assert_response :bad_gateway
    stripe_sessions.before_answer = stripe_sessions.list_failure = nil
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
    assert_equal 0, CheckoutAttempt.count
    CheckoutRequest.sole
  end

  def assert_one_request_sent(times:)
    assert_equal times, stripe_sessions.sent.size
    assert_equal 1, stripe_sessions.sent.uniq.size, "a Checkout request was sent again with another key or other parameters"
  end

  test "a Checkout whose every reply was lost is asked for again by the next request, with its key and parameters" do
    request = lose_a_checkout
    assert_equal [@user.id, "plus", false], [request.user_id, request.plan, request.livemode]

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_one_request_sent times: Stripe.max_network_retries + 2
    assert_equal [request.idempotency_key, StripeStub::PRICES["plus"]],
      [stripe_sessions.sent.first.first, stripe_sessions.sent.first.last.dig("line_items", "0", "price")]
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
    assert_equal [%w[open plus cs_test_1]], CheckoutAttempt.pluck(:status, :plan, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "a Checkout whose every reply was lost is recorded in the same call when Stripe lists its session" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.before_answer = -> { raise Net::ReadTimeout }
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_equal [%w[open cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "a lost Checkout whose key Stripe keeps answering with a failure is recorded from Stripe's list" do
    lose_a_checkout
    stripe_sessions.refuse_replays = 500

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
    assert_equal [%w[open cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count

  end

  # Stripe answered the key with a failure and lists no session of it: the
  # key can never give a session, so the request is retired.
  test "a Checkout Stripe fails and lists no session of is retired, and the next choice is asked for with a new key" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.failing = true
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :bad_gateway
    assert_equal [0, 0], [CheckoutRequest.count, CheckoutAttempt.count]

    # Stripe works again, and still answers the first key with its failure.
    stripe_sessions.failing = false
    json_post "/subscription/checkout", { plan: "pro" }
    assert_response :created
    assert_equal ["https://checkout.stripe.com/c/pay/cs_test_1", "pro"], response.parsed_body.fetch("checkout").values_at("url", "plan")
    assert_equal 2, stripe_sessions.sent.map(&:first).uniq.size
    assert_equal [%w[open pro]], CheckoutAttempt.pluck(:status, :plan)
  end

  test "a lost Checkout whose key Stripe keeps answering with a failure, with no session listed, blocks neither a plan choice nor Cancel" do
    bind_customer
    stripe_sessions
    lost = -> { CheckoutRequest.place!(@user, "plus", StripeCustomer.for(@user)).tap { |request| stripe_sessions.failed << request.idempotency_key } }

    [ "pro", "plus" ].each_with_index do |plan, index|
      request = lost.call
      json_post "/subscription/checkout", { plan: plan }
      assert_response :created
      assert_equal ["https://checkout.stripe.com/c/pay/cs_test_#{index + 1}", plan], response.parsed_body.fetch("checkout").values_at("url", "plan")
      assert_not_equal request.idempotency_key, stripe_sessions.sent.last.first
      assert_equal 0, CheckoutRequest.count
      CheckoutAttempt.delete_all
    end

    lost.call
    delete "/subscription/checkout", headers: auth
    assert_response :no_content
    assert_equal 0, CheckoutRequest.count
    assert_equal 2, stripe_sessions.created.size
  end

  test "choosing the plan again after its Price changed expires the session at the former Price and opens one at the Price now" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    2.times do
      json_post "/subscription/checkout", { plan: "plus" }
      assert_response :created
      assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    end
    assert_equal [StripeStub::PRICES["plus"]], CheckoutAttempt.pluck(:stripe_price_id)

    # The admin lowered the price after the owner's first Checkout opened.
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_2", response.parsed_body.dig("checkout", "url")
    assert_equal [[StripeStub::PRICES["plus"], "expired"], %w[price_test_plus_2 open]],
      stripe_sessions.created.values.map { |session| session.values_at(:price, :status) }
    assert_equal [%w[expired cs_test_1], %w[open cs_test_2]], CheckoutAttempt.order(:id).pluck(:status, :stripe_session_id)
    assert_equal "price_test_plus_2", CheckoutAttempt.find_by!(status: "open").stripe_price_id
  end

  test "an open session recorded without its Price, as the previous release records it, has its Price read from Stripe before its page is answered" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    CheckoutAttempt.update_all(stripe_price_id: nil)

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_equal [StripeStub::PRICES["plus"]], CheckoutAttempt.pluck(:stripe_price_id)

    CheckoutAttempt.update_all(stripe_price_id: nil)
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_2", response.parsed_body.dig("checkout", "url")
    assert_equal %w[expired open], stripe_sessions.created.values.pluck(:status)
  end

  test "a lost Checkout made at a Price the plan has left is expired, and the owner's Checkout opens at the plan's Price now" do
    lose_a_checkout
    # The admin lowered the price: a new Price, the former one still active.
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_2", response.parsed_body.dig("checkout", "url")
    assert_equal [[StripeStub::PRICES["plus"], "expired"], %w[price_test_plus_2 open]],
      stripe_sessions.created.values.map { |session| session.values_at(:price, :status) }
    assert_equal [%w[expired cs_test_1], %w[open cs_test_2]], CheckoutAttempt.order(:id).pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "a Checkout that never reached Stripe is not sent at a Price the plan has left, though Stripe would still take it" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.before_arrival = -> { raise Net::OpenTimeout }
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :bad_gateway
    stripe_sessions.before_arrival = nil
    first = CheckoutRequest.sole
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_equal ["price_test_plus_2"], stripe_sessions.prices
    assert_not_includes stripe_sessions.sent.map(&:first), first.idempotency_key
    assert_equal [%w[open cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "a superseded Checkout request stays while Stripe cannot list the Customer's sessions" do
    request = lose_a_checkout
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")
    stripe_sessions.list_failure = Net::ReadTimeout

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :bad_gateway
    assert_equal request.id, CheckoutRequest.sole.id
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
  end

  test "a Checkout call that another call of the owner overtook answers 503 to try again" do
    Billing::Checkout.singleton_class.alias_method :open_as_written, :open
    Billing::Checkout.define_singleton_method(:open) { |*| raise Billing::Checkout::Busy }
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :service_unavailable
    assert_equal ["Subscriptions are not available right now.", "1"],
      [response.parsed_body.fetch("error"), response.headers["Retry-After"]]
  ensure
    Billing::Checkout.singleton_class.alias_method :open, :open_as_written
    Billing::Checkout.singleton_class.remove_method :open_as_written
  end

  def subscribe_live
    StripeCustomer.create!(user: @user, livemode: true, customer_id: "cus_live_1")
    Subscription.create!(user: @user, livemode: true, stripe_subscription_id: "sub_live_1", stripe_created_at: Time.current,
      plan: "plus", status: "past_due", failed_invoice_id: "in_live_1", failed_amount_cents: 2000, failed_currency: "usd",
      first_failed_at: 1.day.ago, payment_due_by: 13.days.from_now)
  end

  test "without the Stripe key the read answers 503 for an owner with a live Customer, and none only for one without" do
    ENV.delete("STRIPE_SECRET_KEY")
    get "/subscription", headers: auth
    assert_response :success
    assert_equal "none", response.parsed_body.dig("subscription", "status")

    subscribe_live
    get "/subscription", headers: auth
    assert_response :service_unavailable
    assert_nil response.parsed_body["subscription"]
  end

  # The key says which Stripe environment the service is in; the webhook
  # secret does not, so the stored subscription is read without it.
  test "without only the webhook secret the read answers the stored live subscription" do
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(32)
    ENV.delete("STRIPE_WEBHOOK_SECRET")
    subscribe_live
    get "/subscription", headers: auth
    assert_response :success
    assert_equal "payment_due", response.parsed_body.dig("subscription", "status")
    assert_not_requested :any, /stripe\.com/

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :service_unavailable
  end

  test "a Checkout that never reached Stripe and is for a Price Stripe has archived is removed once Stripe lists no session, and made again" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.before_arrival = -> { raise Net::OpenTimeout }
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :bad_gateway
    stripe_sessions.before_arrival = nil
    first = CheckoutRequest.sole
    assert_empty stripe_sessions.created

    # The admin moved the plan to a new Price and archived the old one.
    Plan.find_by!(key: "plus").update!(stripe_price_id: "price_test_plus_2")
    stripe_sessions.archived << StripeStub::PRICES["plus"]
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_requested :get, %r{/checkout/sessions\?.*customer=cus_test_1}, at_least_times: 1
    assert_not_includes stripe_sessions.sent.map(&:first), first.idempotency_key
    assert_equal ["price_test_plus_2"], stripe_sessions.prices
    assert_equal [%w[open cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "a lost Checkout that Stripe refuses when asked again is kept as the session Stripe lists for it" do
    lose_a_checkout
    stripe_sessions.refuse_replays = true

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", response.parsed_body.dig("checkout", "url")
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
    assert_equal [%w[open cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "a lost Checkout for another plan is asked for again, then expired before the new one" do
    lose_a_checkout
    json_post "/subscription/checkout", { plan: "pro" }
    assert_response :created
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_2", response.parsed_body.dig("checkout", "url")
    assert_equal %w[expired open], stripe_sessions.created.values.pluck(:status)
    assert_equal [%w[plus expired cs_test_1], %w[pro open cs_test_2]],
      CheckoutAttempt.order(:id).pluck(:plan, :status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "cancelling a lost Checkout asks for it again with its key and expires it" do
    request = lose_a_checkout
    delete "/subscription/checkout", headers: auth
    assert_response :no_content
    assert_one_request_sent times: Stripe.max_network_retries + 2
    assert_equal request.idempotency_key, stripe_sessions.sent.last.first
    assert_equal "expired", stripe_sessions.created.fetch("cs_test_1").fetch(:status)
    assert_equal [%w[expired cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
  end

  test "cancelling a Checkout that never reached Stripe and is refused now leaves nothing, with no session made" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.before_arrival = -> { raise Net::OpenTimeout }
    json_post "/subscription/checkout", { plan: "plus" }
    stripe_sessions.before_arrival = nil
    stripe_sessions.archived << StripeStub::PRICES["plus"]

    delete "/subscription/checkout", headers: auth
    assert_response :no_content
    assert_empty stripe_sessions.created
    assert_equal [0, 0], [CheckoutAttempt.count, CheckoutRequest.count]
  end

  test "reopening a Checkout that was paid without its webhook records the subscription and refuses another" do
    stub_checkout_creation
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :created
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)

    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :conflict
    assert_requested :post, "#{StripeStub::API}/checkout/sessions", times: 1
    assert_equal "complete", CheckoutAttempt.sole.status
    get "/subscription", headers: auth
    assert_equal ["active", "plus"], response.parsed_body.fetch("subscription").values_at("status", "plan")
  end

  test "an expired native session is refused by every billing call" do
    UserSession.where(user: @user).update_all(expires_at: 1.second.ago)
    get "/subscription", headers: auth
    assert_response :unauthorized
    get "/subscription/receipts", headers: auth
    assert_response :unauthorized
    json_post "/subscription/checkout", { plan: "plus" }
    assert_response :unauthorized
    json_post "/subscription/portal"
    assert_response :unauthorized
    json_post "/subscription/plan", { plan: "pro" }
    assert_response :unauthorized
    json_post "/subscription/cancel"
    assert_response :unauthorized
    delete "/subscription/checkout", headers: auth
    assert_response :unauthorized
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "another owner's calls never reach this owner's Customer, subscription or Checkout" do
    subscribe
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_mine", expires_at: 1.day.from_now)
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    token = UserSession.issue(other, "native")

    json_post "/subscription/portal", {}, token: token
    assert_response :conflict
    json_post "/subscription/plan", { plan: "pro" }, token: token
    assert_response :conflict
    json_post "/subscription/cancel", {}, token: token
    assert_response :conflict
    delete "/subscription/checkout", headers: auth(token)
    assert_response :no_content
    assert_not_requested :any, /api\.stripe\.com/

    stub_stripe(:post, "/customers", customer_object("cus_test_2"))
    create = stub_stripe(:post, "/checkout/sessions") do |request|
      assert_equal ["cus_test_2", other.id], stripe_form(request).values_at("customer", "client_reference_id")
      checkout_object("cs_test_theirs").merge(customer: "cus_test_2")
    end
    json_post "/subscription/checkout", { plan: "plus" }, token: token
    assert_response :created
    assert_requested create, times: 1
    assert_equal ["open", "pro", "cs_test_mine"], CheckoutAttempt.find_by!(user: @user).then { |a| [a.status, a.plan, a.stripe_session_id] }
    assert_equal ["active", "plus", "sub_test_1"], Subscription.sole.then { |s| [s.status, s.plan, s.stripe_subscription_id] }
  end

  test "the return page tells the owner to go back to the app" do
    get "/subscription/return"
    assert_response :success
    assert_includes response.body, "return to Leverage"
  end
end
