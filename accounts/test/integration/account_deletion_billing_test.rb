require "test_helper"

# Deleting an account that has a Stripe Customer (FR-086, ADR 0023): refused
# while Stripe would still bill its subscription, otherwise the billing rows
# go with the account and Stripe is not called.
class AccountDeletionBillingTest < ActionDispatch::IntegrationTest
  include StripeStub

  EMAIL = "subscriber@example.test"
  PASSWORD = "a long example passphrase"
  PERIOD_END = Time.utc(2027, 1, 15, 10, 30, 0)

  setup do
    @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    @native = UserSession.issue(@user, "native")
  end

  def delete_natively(token = @native)
    post "/account_deletion", params: { account_deletion: { password: PASSWORD, confirmation: "delete" } }, as: :json,
      headers: { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def subscribe(livemode: false, **attributes)
    StripeCustomer.create!(user: @user, livemode: livemode, customer_id: "cus_test_#{livemode}")
    Subscription.create!({ user: @user, livemode: livemode, stripe_subscription_id: "sub_test_#{livemode}",
      stripe_created_at: Time.current, plan: "plus", status: "active", current_period_end: PERIOD_END }.merge(attributes))
  end

  def assert_kept
    assert User.exists?(@user.id)
    assert_equal 1, StripeCustomer.count
    assert_equal 1, Subscription.count
    assert_empty AccountDeletionNotice.all
    get "/session", headers: { "Authorization" => "Bearer #{@native}", "Accept" => "application/json" }
    assert_response :success
  end

  def assert_deleted_without_stripe
    assert_response :no_content
    assert_empty User.all
    assert_empty StripeCustomer.all
    assert_empty Subscription.all
    assert_empty CheckoutAttempt.all
    assert_equal [EMAIL], AccountDeletionNotice.pluck(:email_address)
    assert_not_requested :any, /stripe\.com/
  end

  # Stripe is asked for the Customer's subscriptions and nothing else.
  def assert_deleted_after_listing(list)
    assert_response :no_content
    assert_empty User.all
    assert_empty StripeCustomer.all
    assert_empty Subscription.all
    assert_empty CheckoutAttempt.all
    assert_equal [EMAIL], AccountDeletionNotice.pluck(:email_address)
    assert_requested list, times: 1
    assert_not_requested :post, /stripe\.com/
    assert_not_requested :delete, /stripe\.com/
  end

  test "a running subscription refuses a native deletion with its own code, keeping every session and row" do
    [
      { status: "active" },
      { status: "trialing" },
      { status: "past_due", failed_invoice_id: "in_test_1", failed_amount_cents: 2000, failed_currency: "usd",
        first_failed_at: 2.days.ago, payment_due_by: 12.days.from_now },
      # Set to end, but a failed payment is still being retried.
      { status: "past_due", cancel_at_period_end: true, failed_invoice_id: "in_test_1", failed_amount_cents: 2000,
        failed_currency: "usd", first_failed_at: 2.days.ago, payment_due_by: 12.days.from_now },
      { status: "unpaid" },
      # Its first invoice can still be paid, for about 23 hours, and then it
      # bills; it ends as incomplete_expired otherwise. Its message says so.
      { status: "incomplete", message: User::SUBSCRIPTION_PENDING },
      # A cancellation date after the period ends leaves one more payment.
      { status: "active", cancel_at: PERIOD_END + 10.days }
    ].each do |attributes|
      Subscription.delete_all
      StripeCustomer.delete_all
      message = attributes.delete(:message) || User::SUBSCRIPTION_RUNNING
      subscribe(**attributes)

      delete_natively
      assert_response :conflict, attributes.inspect
      body = response.parsed_body
      assert_equal "subscription_running", body.fetch("code")
      assert_equal message, body.fetch("error")
      assert_match(/Cancel/, body.fetch("error"))
      assert_kept
    end
    assert_not_requested :any, /stripe\.com/
  end

  test "a refusal does not use the sign-in failure allowance" do
    subscribe
    11.times do
      delete_natively
      assert_response :conflict
    end
    post "/session", params: { session: { email_address: EMAIL, password: PASSWORD } }, as: :json
    assert_response :created
  end

  test "the web deletion page says how a subscription is handled and refuses while one runs" do
    subscribe
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    get "/account_deletion/new"
    assert_select "body", /cancel it first/
    assert_select "body", /rest of the paid period is lost/

    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_response :conflict
    assert_select "[role=status]", User::SUBSCRIPTION_RUNNING_WEB
    assert_kept
    get "/account"
    assert_response :success
  end

  def open_checkout
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1", expires_at: 1.day.from_now)
  end

  test "an account with a Customer and no Checkout or subscription is deleted with its binding once Stripe lists none it bills" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    list = customer_subscriptions
    delete_natively
    assert_deleted_after_listing(list)
  end

  test "an open Checkout Session is expired in Stripe, once and with its key, before the account goes" do
    attempt = open_checkout
    customer_subscriptions
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    expire = stub_stripe(:post, "/checkout/sessions/cs_test_1/expire", checkout_object("cs_test_1", status: "expired"))
    delete_natively
    assert_response :no_content
    assert_requested expire, times: 1, headers: { "Idempotency-Key" => "checkout-attempt-#{attempt.id}-expire" }
    assert_empty User.all
    assert_empty StripeCustomer.all
    assert_empty CheckoutAttempt.all
  end

  # A Checkout request no worker sent to Stripe.
  def lose_a_checkout
    stripe_sessions
    customer = StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    CheckoutRequest.place!(@user, "pro", customer)
  end

  # A Checkout request Stripe created cs_test_1 for, whose answer was lost.
  def lose_an_answered_checkout
    lose_a_checkout.tap do |request|
      Billing.client.v1.checkout.sessions.create(request.params, { idempotency_key: request.idempotency_key })
    end
  end

  # What a worker that exits raises through the code: nothing rescues it.
  class WorkerExit < Exception; end

  test "a Checkout request whose session Stripe holds has that session expired before the account goes, and no other is asked for" do
    request = lose_an_answered_checkout
    customer_subscriptions
    delete_natively
    assert_response :no_content
    assert_equal [request.idempotency_key], stripe_sessions.sent.map(&:first), "the deletion asked Stripe for a session"
    assert_equal ["expired"], stripe_sessions.created.values.pluck(:status)
    assert_empty User.all
    assert_equal [0, 0], [CheckoutAttempt.count, CheckoutRequest.count]
  end

  test "the deletion asks Stripe for no session of a request no worker sent, and waits until none can be on its way" do
    request = lose_a_checkout
    delete_natively
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert_equal request.id, CheckoutRequest.sole.id
    assert User.exists?(@user.id)

    # Stripe lists no session of it, and no create of it can still run.
    request.update_columns(updated_at: (Billing::Checkout::IN_FLIGHT + 1.second).ago)
    customer_subscriptions
    delete_natively
    assert_response :no_content
    assert_empty stripe_sessions.sent
    assert_empty stripe_sessions.created
    assert_empty User.all
    assert_equal [0, 0], [CheckoutAttempt.count, CheckoutRequest.count]
  end

  test "a session the deletion finds for a request is recorded before it is expired, so a worker exit or a failed expiry leaves it for the next deletion" do
    lose_an_answered_checkout
    expiry = %r{/checkout/sessions/cs_test_1/expire\z}
    exits = stub_request(:post, expiry).to_raise(WorkerExit)
    assert_raises(WorkerExit) { delete_natively }
    assert_equal [%w[open cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal 0, CheckoutRequest.count
    assert User.exists?(@user.id)
    remove_request_stub(exits)

    fails = stub_request(:post, expiry).to_return(stripe_json({ error: { type: "api_error", message: "made-up failure" } }, status: 500))
    delete_natively
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert_equal [%w[open cs_test_1]], CheckoutAttempt.pluck(:status, :stripe_session_id)
    assert_equal "open", stripe_sessions.created.fetch("cs_test_1").fetch(:status)
    assert User.exists?(@user.id)
    remove_request_stub(fails)

    customer_subscriptions
    delete_natively
    assert_response :no_content
    assert_equal "expired", stripe_sessions.created.fetch("cs_test_1").fetch(:status)
    assert_empty User.all
  end

  test "a Checkout request Stripe cannot answer refuses the deletion as retryable and is kept" do
    request = lose_a_checkout
    request.update_columns(updated_at: 1.hour.ago)
    stripe_sessions.list_failure = Net::ReadTimeout
    delete_natively
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert User.exists?(@user.id)
    assert_equal request.id, CheckoutRequest.sole.id

    ENV.delete("STRIPE_SECRET_KEY")
    delete_natively
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert_equal request.id, CheckoutRequest.sole.id
  end

  # Without its Stripe key the service reads as the sandbox. A live
  # Checkout the owner could still pay must stop the deletion all the same.
  test "with neither Stripe secret, a live open Checkout or Checkout request refuses the deletion as retryable" do
    customer = StripeCustomer.create!(user: @user, livemode: true, customer_id: "cus_live_1")
    StripeStub.environment.each_key { |name| ENV.delete(name) }
    [
      -> { CheckoutAttempt.create!(user: @user, livemode: true, plan: "pro", stripe_session_id: "cs_live_1", expires_at: 1.day.from_now) },
      -> { CheckoutRequest.create!(id: SecureRandom.uuid, user: @user, livemode: true, plan: "pro", params: { customer: customer.customer_id }) }
    ].each do |open_live_checkout|
      row = open_live_checkout.call
      delete_natively
      assert_response :service_unavailable
      assert_equal "billing_unavailable", response.parsed_body.fetch("code")
      assert User.exists?(@user.id)
      assert_equal 1, StripeCustomer.count
      assert_not_requested :any, /stripe\.com/
      row.destroy!
    end
  end

  # A live key cannot expire a sandbox session, and a sandbox Checkout the
  # owner could still pay must not lose its rows. Stripe ends it by itself
  # at its expiry: from then on the account goes with no Stripe call.
  test "a live service refuses to delete an account whose sandbox Checkout may still be paid, until it lapses" do
    customer = StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    lifetime = Billing::Checkout::SESSION_LIFETIME
    [
      [-> { CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1", expires_at: 1.hour.from_now) },
        ->(row) { row.update_columns(expires_at: 1.second.ago) }],
      # Defensive fallback: attempts get an expiry when created, but a row without one still lapses a lifetime after it was recorded.
      [-> { CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1") },
        ->(row) { row.update_columns(created_at: (lifetime + 1.second).ago) }],
      [-> { CheckoutRequest.create!(id: SecureRandom.uuid, user: @user, livemode: false, plan: "pro", params: { customer: customer.customer_id }) },
        ->(row) { row.update_columns(updated_at: (Billing::Checkout::IN_FLIGHT + lifetime + 1.second).ago) }]
    ].each do |open_sandbox_checkout, lapse|
      row = open_sandbox_checkout.call
      delete_natively
      assert_response :service_unavailable
      assert_equal "billing_unavailable", response.parsed_body.fetch("code")
      assert_equal User::CHECKOUT_ELSEWHERE, response.parsed_body.fetch("error")
      assert_operator response.headers["Retry-After"].to_i, :>, 60
      assert_in_delta expected_wait(row, lifetime), response.headers["Retry-After"].to_i, 60
      assert User.exists?(@user.id)
      assert row.class.exists?(row.id), "the sandbox Checkout's row was deleted"
      assert_empty AccountDeletionNotice.all
      assert_not_requested :any, /stripe\.com/

      lapse.call(row)
      delete_natively
      assert_deleted_without_stripe
      assert_empty CheckoutRequest.all

      AccountDeletionNotice.delete_all
      @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
      @native = UserSession.issue(@user, "native")
      customer = StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    end
  end

  def expected_wait(row, lifetime)
    deadline = case row
    when CheckoutAttempt then row.expires_at || row.created_at + lifetime
    else row.updated_at + Billing::Checkout::IN_FLIGHT + lifetime
    end
    deadline - Time.current
  end

  test "a live service with a live and a sandbox open Checkout expires the live one, then refuses for the sandbox one" do
    StripeCustomer.create!(user: @user, livemode: true, customer_id: "cus_live_1")
    live = CheckoutAttempt.create!(user: @user, livemode: true, plan: "pro", stripe_session_id: "cs_live_1", expires_at: 1.day.from_now)
    sandbox = CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1", expires_at: 1.hour.from_now)
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    stub_stripe(:get, "/checkout/sessions/cs_live_1", checkout_object("cs_live_1").merge(customer: "cus_live_1"))
    expire = stub_stripe(:post, "/checkout/sessions/cs_live_1/expire",
      checkout_object("cs_live_1", status: "expired").merge(customer: "cus_live_1"))
    delete_natively
    assert_requested expire, times: 1
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert_equal User::CHECKOUT_ELSEWHERE, response.parsed_body.fetch("error")
    assert_equal "expired", live.reload.status
    assert_equal "open", sandbox.reload.status
    assert User.exists?(@user.id)
    assert_empty AccountDeletionNotice.all
  end

  test "a service on a sandbox key says it waits for live keys when the owner's live Checkout is open, and keeps the code" do
    customer = StripeCustomer.create!(user: @user, livemode: true, customer_id: "cus_live_1")
    [
      -> { CheckoutAttempt.create!(user: @user, livemode: true, plan: "pro", stripe_session_id: "cs_live_1", expires_at: 1.day.from_now) },
      -> { CheckoutRequest.create!(id: SecureRandom.uuid, user: @user, livemode: true, plan: "pro", params: { customer: customer.customer_id }) }
    ].each do |open_live_checkout|
      row = open_live_checkout.call
      [-> {}, -> { ENV.delete("STRIPE_SECRET_KEY") }].each do |key_state|
        key_state.call
        delete_natively
        assert_response :service_unavailable
        assert_equal "billing_unavailable", response.parsed_body.fetch("code")
        assert_equal User::LIVE_CHECKOUT_OPEN, response.parsed_body.fetch("error")
        assert_match(/live keys/, response.parsed_body.fetch("error"))
        assert_equal "3600", response.headers["Retry-After"]
        assert User.exists?(@user.id)
      end
      ENV.update(StripeStub.environment)
      row.destroy!
    end
  end

  test "a Stripe failure while a sandbox-key service closes a sandbox Checkout still says a live Checkout waits for a live key" do
    StripeCustomer.create!(user: @user, livemode: true, customer_id: "cus_live_1")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    CheckoutAttempt.create!(user: @user, livemode: true, plan: "pro", stripe_session_id: "cs_live_1", expires_at: 1.day.from_now)
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1", expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    stub_stripe(:get, "/checkout/sessions/cs_live_1", { error: { type: "api_error", message: "made-up outage" } }, status: 500)
    stub_stripe(:post, "/checkout/sessions/cs_test_1/expire", { error: { type: "api_error", message: "made-up outage" } }, status: 500)
    delete_natively
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert_equal User::LIVE_CHECKOUT_OPEN, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
    assert_empty AccountDeletionNotice.all
  end

  test "a sandbox Checkout that is no longer open does not stop a live service's deletion" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", status: "expired", stripe_session_id: "cs_test_x",
      expires_at: 1.hour.from_now)
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    delete_natively
    assert_deleted_without_stripe
  end

  test "a Stripe failure while expiring the Checkout refuses the deletion with a retryable error and changes nothing" do
    open_checkout
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    stub_stripe(:post, "/checkout/sessions/cs_test_1/expire", { error: { type: "api_error", message: "made-up outage" } }, status: 500)

    11.times do
      delete_natively
      assert_response :service_unavailable
      assert_equal "billing_unavailable", response.parsed_body.fetch("code")
      assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
      assert response.headers["Retry-After"].to_i.positive?
    end
    assert User.exists?(@user.id)
    assert_equal "open", CheckoutAttempt.sole.status
    assert_equal 1, StripeCustomer.count
    assert_empty AccountDeletionNotice.all
    get "/session", headers: { "Authorization" => "Bearer #{@native}", "Accept" => "application/json" }
    assert_response :success

    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_response :service_unavailable
    assert_select "[role=status]", User::BILLING_UNAVAILABLE
    assert User.exists?(@user.id)
  end

  test "billing turned off with an open Checkout refuses the deletion as retryable" do
    open_checkout
    ENV.delete("STRIPE_SECRET_KEY")
    delete_natively
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert User.exists?(@user.id)
  end

  test "a Checkout paid before it could be expired starts a subscription that refuses the deletion" do
    open_checkout
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))
    delete_natively
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert User.exists?(@user.id)
    assert_equal "active", Subscription.sole.status
    assert_not_requested :post, "#{StripeStub::API}/checkout/sessions/cs_test_1/expire"
  end

  # A release before #206 marked a paid session complete without writing
  # its subscription when Stripe had not named it yet. Stripe may bill that
  # subscription, so the deletion reads the session before it goes on.
  def complete_without_subscription(livemode: false)
    StripeCustomer.create!(user: @user, livemode: livemode, customer_id: livemode ? "cus_live_1" : "cus_test_1")
    CheckoutAttempt.create!(user: @user, livemode: livemode, plan: "pro", status: "complete",
      stripe_session_id: livemode ? "cs_live_1" : "cs_test_1", expires_at: 1.day.from_now)
  end

  test "a completed Checkout whose subscription no row records refuses a native deletion once Stripe names a running one" do
    complete_without_subscription
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))
    delete_natively
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_equal User::SUBSCRIPTION_RUNNING, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
    assert_equal %w[sub_test_1 active], Subscription.sole.slice(:stripe_subscription_id, :status).values
    assert_empty AccountDeletionNotice.all
    assert_not_requested :post, %r{/checkout/sessions/cs_test_1/expire}
    assert_not_requested :delete, /stripe\.com/
  end

  test "a completed Checkout whose subscription Stripe has not named refuses the web deletion as retryable" do
    complete_without_subscription
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete"))
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_response :service_unavailable
    assert_select "[role=status]", User::BILLING_UNAVAILABLE
    assert User.exists?(@user.id)
    assert_equal "complete", CheckoutAttempt.sole.status
    assert_empty Subscription.all
    assert_empty AccountDeletionNotice.all
    assert_not_requested :delete, /stripe\.com/
  end

  test "a completed Checkout whose subscription has ended lets the deletion go once its row is written" do
    complete_without_subscription
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro", status: "canceled"))
    customer_subscriptions(subscription_object(plan: "pro", status: "canceled"))
    delete_natively
    assert_response :no_content
    assert_empty User.all
    assert_empty Subscription.all
    assert_empty CheckoutAttempt.all
  end

  test "a service on a sandbox key refuses to delete an account with a live completed Checkout no row records" do
    complete_without_subscription(livemode: true)
    delete_natively
    assert_response :service_unavailable
    assert_equal User::LIVE_CHECKOUT_OPEN, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
    assert_not_requested :any, /stripe\.com/
  end

  test "every completed Checkout no row records is read, not only the newest" do
    complete_without_subscription
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", status: "complete",
      stripe_session_id: "cs_test_2", expires_at: 1.day.from_now, created_at: 1.minute.from_now)
    older = stub_stripe(:get, "/checkout/sessions/cs_test_1",
      checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    newer = stub_stripe(:get, "/checkout/sessions/cs_test_2",
      checkout_object("cs_test_2", status: "complete", subscription: "sub_test_2"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object("sub_test_1", plan: "pro"))
    stub_stripe(:get, "/subscriptions/sub_test_2", subscription_object("sub_test_2", plan: "pro", status: "canceled"))
    delete_natively
    assert_requested older, at_least_times: 1
    assert_requested newer, at_least_times: 1
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_equal %w[sub_test_1 active], Subscription.sole.slice(:stripe_subscription_id, :status).values
    assert User.exists?(@user.id)
  end

  test "a live service's sandbox subscription row does not hide a live completed Checkout no row records" do
    subscribe(livemode: false, status: "canceled", ended_at: 1.day.ago)
    complete_without_subscription(livemode: true)
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    session = stub_stripe(:get, "/checkout/sessions/cs_live_1",
      checkout_object("cs_live_1", status: "complete").merge(customer: "cus_live_1"))
    delete_natively
    assert_requested session, at_least_times: 1
    assert_response :service_unavailable
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
    assert_equal "complete", CheckoutAttempt.sole.status
    assert_empty AccountDeletionNotice.all
  end

  # Stripe answers resource_missing (404) for a session it does not hold
  # under this key: test data deleted from the sandbox, or a key of another
  # Stripe account. A second such answer is taken as final: the
  # Customer's subscriptions are listed instead, so that one Stripe still
  # bills is recorded and refuses the deletion.
  def missing_session(id = "cs_test_1", answers: [404, 404])
    missing = stripe_json({ error: { type: "invalid_request_error", code: "resource_missing", param: "id",
      message: "No such checkout.session: '#{id}'" } }, status: 404)
    found = stripe_json(checkout_object(id, status: "complete", subscription: "sub_test_1"))
    failed = stripe_json({ error: { type: "api_error", message: "made-up outage" } }, status: 500)
    replies = answers.map { |answer| { 404 => missing, 200 => found, 500 => failed }.fetch(answer) }
    stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/checkout/sessions/#{id}(\?.*)?\z}).to_return(*replies)
  end

  def customer_subscriptions(*subscriptions)
    stub_stripe(:get, "/subscriptions", { object: "list", url: "/v1/subscriptions", has_more: false, data: subscriptions })
  end

  test "a completed Checkout Stripe twice says it does not hold lets the deletion go when no subscription is running" do
    [[], [subscription_object("sub_test_9", plan: "pro", status: "canceled")]].each do |listed|
      complete_without_subscription
      session = missing_session
      list = customer_subscriptions(*listed)
      delete_natively
      assert_requested session, times: 2
      # Once to record what has not ended, once before the deletion goes on.
      assert_requested list, times: 2
      assert_response :no_content
      assert_empty User.all
      assert_empty CheckoutAttempt.all
      assert_not_requested :post, /stripe\.com/
      assert_not_requested :delete, /stripe\.com/

      WebMock::RequestRegistry.instance.reset!
      AccountDeletionNotice.delete_all
      @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
      @native = UserSession.issue(@user, "native")
    end
  end

  test "a completed Checkout Stripe twice says it does not hold still refuses while the Customer has a running subscription" do
    complete_without_subscription
    missing_session
    customer_subscriptions(subscription_object("sub_test_8", plan: "pro", status: "canceled"),
      subscription_object("sub_test_7", plan: "pro"))
    stub_stripe(:get, "/subscriptions/sub_test_7", subscription_object("sub_test_7", plan: "pro"))
    delete_natively
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_equal %w[sub_test_7 active], Subscription.sole.slice(:stripe_subscription_id, :status).values
    # Kept complete, so the next deletion lists the subscriptions again.
    assert_equal "complete", CheckoutAttempt.sole.status
    assert User.exists?(@user.id)
    assert_not_requested :post, /stripe\.com/
    assert_not_requested :delete, /stripe\.com/
  end

  # Deleted sandbox test data takes the Customer with the session: no
  # subscription can bill a Customer Stripe does not hold. A key of another
  # Stripe account would make every Customer look missing, so the answer is
  # trusted only while the key's account is the one STRIPE_ACCOUNT_ID names.
  def customer_missing(account: "acct_test_1", expected: "acct_test_1", account_status: 200)
    @saved_environment["STRIPE_ACCOUNT_ID"] = ENV["STRIPE_ACCOUNT_ID"] unless @saved_environment.key?("STRIPE_ACCOUNT_ID")
    expected ? ENV["STRIPE_ACCOUNT_ID"] = expected : ENV.delete("STRIPE_ACCOUNT_ID")
    complete_without_subscription
    missing_session
    reply = account_status == 200 ? { id: account, object: "account" } : { error: { type: "api_error", message: "made-up outage" } }
    read = stub_stripe(:get, "/account", reply, status: account_status)
    list = stub_stripe(:get, "/subscriptions", { error: { type: "invalid_request_error", code: "resource_missing",
      param: "customer", message: "No such customer: 'cus_test_1'" } }, status: 400)
    [read, list]
  end

  test "a completed Checkout whose session and Customer the expected Stripe account does not hold lets the deletion go" do
    read, list = customer_missing
    delete_natively
    assert_requested list, times: 2
    # Once for the deletion, however many lists it makes.
    assert_requested read, times: 1
    assert_response :no_content
    assert_empty User.all
    assert_not_requested :post, /stripe\.com/
  end

  # With an expected account that the key's is not, or that cannot be
  # read, the deletion refuses before it relies on, or makes, any list.
  def assert_customer_missing_refused(list, listed: true)
    delete_natively
    listed ? assert_requested(list, at_least_times: 1) : assert_not_requested(list)
    assert_response :service_unavailable
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
    assert_equal "complete", CheckoutAttempt.sole.status
    assert_not_requested :post, /stripe\.com/
  end

  test "a missing Customer refuses as retryable when the key is of another Stripe account" do
    _, list = customer_missing(account: "acct_test_other")
    assert_customer_missing_refused(list, listed: false)
  end

  test "a missing Customer refuses as retryable when no Stripe account is configured" do
    _, list = customer_missing(expected: nil)
    assert_customer_missing_refused(list)
  end

  test "a missing Customer refuses as retryable when the key's account cannot be read" do
    _, list = customer_missing(account_status: 500)
    assert_customer_missing_refused(list, listed: false)
  end

  # An open Checkout whose session Stripe twice says it does not hold
  # cannot be expired or read, so without a way out it would refuse every
  # deletion. It is set aside as a completed one is: the Customer's
  # subscriptions are listed, and it becomes missing unless one bills.
  test "an open Checkout Stripe twice says it does not hold lets the deletion go when no subscription is running" do
    open_checkout
    session = missing_session
    list = customer_subscriptions(subscription_object("sub_test_9", plan: "pro", status: "canceled"))
    delete_natively
    assert_requested session, times: 2
    # Once to record what has not ended, once before the deletion goes on.
    assert_requested list, times: 2
    assert_response :no_content
    assert_empty User.all
    assert_empty CheckoutAttempt.all
    assert_not_requested :post, /stripe\.com/
    assert_not_requested :delete, /stripe\.com/
  end

  test "an open Checkout Stripe twice says it does not hold still refuses while the Customer has a running subscription" do
    open_checkout
    missing_session
    customer_subscriptions(subscription_object("sub_test_7", plan: "pro"))
    stub_stripe(:get, "/subscriptions/sub_test_7", subscription_object("sub_test_7", plan: "pro"))
    delete_natively
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_equal %w[sub_test_7 active], Subscription.sole.slice(:stripe_subscription_id, :status).values
    # Kept open, so the next deletion reads it again.
    assert_equal "open", CheckoutAttempt.sole.status
    assert User.exists?(@user.id)
    assert_not_requested :post, /stripe\.com/
  end

  # Set aside, it reads as expired: the app is told it can no longer be
  # paid here, not that it was paid, when a later step of the deletion
  # fails and the account stays.
  test "an open Checkout set aside after two missing reads answers expired when the deletion then fails" do
    attempt = open_checkout
    attempt.update!(public_id: SecureRandom.uuid)
    missing_session
    stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/subscriptions(\?.*)?\z}).to_return(
      stripe_json({ object: "list", url: "/v1/subscriptions", has_more: false, data: [] }),
      stripe_json({ error: { type: "invalid_request_error", message: "made-up refusal" } }, status: 400))
    delete_natively
    assert_response :service_unavailable
    assert User.exists?(@user.id)
    assert_equal "expired", CheckoutAttempt.sole.status
    get "/subscription/checkout", params: { attempt: attempt.public_id },
      headers: { "Authorization" => "Bearer #{@native}", "Accept" => "application/json" }
    assert_response :success
    assert_equal "expired", response.parsed_body.dig("checkout", "status")
  end

  test "an open Checkout Stripe finds on the second read takes the usual path" do
    open_checkout
    session = missing_session(answers: [404, 200])
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))
    delete_natively
    assert_requested session, times: 2
    assert_not_requested :get, %r{/v1/subscriptions(\?.*)?\z}
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_equal "complete", CheckoutAttempt.sole.status
  end

  test "a completed Checkout Stripe finds on the second read takes the usual path" do
    complete_without_subscription
    session = missing_session(answers: [404, 200])
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))
    delete_natively
    assert_requested session, times: 2
    assert_not_requested :get, %r{/v1/subscriptions(\?.*)?\z}
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_equal "complete", CheckoutAttempt.sole.status
  end

  test "a completed Checkout whose read fails otherwise, or whose subscriptions cannot be listed, refuses as retryable" do
    [
      -> { missing_session(answers: [500, 500, 500, 500]) },
      -> { missing_session(answers: [404, 500, 500, 500]) },
      lambda {
        missing_session
        stub_stripe(:get, "/subscriptions", { error: { type: "api_error", message: "made-up outage" } }, status: 500)
      },
      # The session names a subscription Stripe does not find: Stripe keeps
      # every subscription, ended ones too, so this is not taken as final.
      lambda {
        stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
        stub_stripe(:get, "/subscriptions/sub_test_1", { error: { type: "invalid_request_error", code: "resource_missing",
          message: "No such subscription: 'sub_test_1'" } }, status: 404)
      }
    ].each do |answers|
      attempt = complete_without_subscription
      answers.call
      delete_natively
      assert_response :service_unavailable
      assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
      assert User.exists?(@user.id)
      assert_equal "complete", attempt.reload.status
      assert_empty Subscription.all
      assert_not_requested :post, /stripe\.com/

      WebMock::RequestRegistry.instance.reset!
      CheckoutAttempt.delete_all
      StripeCustomer.delete_all
    end
  end

  test "a subscription that has ended or will not bill again is deleted with the account" do
    [
      { status: "canceled", ended_at: 1.day.ago },
      { status: "incomplete_expired" },
      { status: "active", cancel_at_period_end: true },
      { status: "active", cancel_at: PERIOD_END },
      { status: "trialing", cancel_at_period_end: true }
    ].each_with_index do |attributes, index|
      if index.positive?
        AccountDeletionNotice.delete_all
        @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
        @native = UserSession.issue(@user, "native")
      end
      subscribe(**attributes)
      CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", status: "expired", stripe_session_id: "cs_test_x")
      list = customer_subscriptions(subscription_object("sub_test_false", period_end: PERIOD_END,
        **attributes.slice(:status, :cancel_at_period_end, :cancel_at)))

      delete_natively
      assert_deleted_after_listing(list)
      WebMock::RequestRegistry.instance.reset!
    end
  end

  test "the browser deletes an account whose subscription is set to end and signs out" do
    subscribe(cancel_at_period_end: true)
    customer_subscriptions(subscription_object("sub_test_false", cancel_at_period_end: true))
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_redirected_to "/session/new"
    assert_empty User.all
    assert_empty Subscription.all
    assert_empty StripeCustomer.all
  end

  test "a live subscription refuses deletion whatever the service's environment, a sandbox one only in the sandbox" do
    subscribe(livemode: true)
    delete_natively
    assert_response :conflict
    assert_kept

    Subscription.delete_all
    StripeCustomer.delete_all
    subscribe(livemode: false)
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    delete_natively
    assert_deleted_without_stripe
  end

  # The one row per environment holds the newest ongoing subscription
  # (Billing::Sync), so the deletion lists every subscription of the
  # Customer at Stripe and judges each as the row would be judged.
  def list_subscriptions(*pages)
    replies = pages.each_with_index.map do |data, index|
      stripe_json({ object: "list", url: "/v1/subscriptions", has_more: index < pages.size - 1, data: data })
    end
    stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/subscriptions\?.*\z}).to_return(*replies)
  end

  # Every page asks for the Customer's subscriptions of every status.
  def assert_listed_with_query(customer, times: 1)
    assert_requested :get, "#{StripeStub::API}/subscriptions",
      query: hash_including("customer" => customer, "status" => "all", "limit" => "100"), times: times
  end

  def assert_refused_as_running
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert User.exists?(@user.id)
    assert_empty AccountDeletionNotice.all
    assert_not_requested :post, /stripe\.com/
    assert_not_requested :delete, /stripe\.com/
  end

  test "an older subscription Stripe still bills refuses the deletion when the row holds a newer one set to end" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_new", stripe_created_at: Time.utc(2026, 11, 20),
      plan: "pro", status: "active", cancel_at_period_end: true, current_period_end: PERIOD_END)
    list = list_subscriptions([subscription_object("sub_new", plan: "pro", created: Time.utc(2026, 11, 20), cancel_at_period_end: true),
      subscription_object("sub_old", plan: "pro", created: Time.utc(2026, 11, 1))])
    delete_natively
    assert_requested list, times: 1
    assert_listed_with_query("cus_test_1")
    assert_refused_as_running
    assert_equal "sub_new", Subscription.sole.stripe_subscription_id
  end

  test "the admin Delete lists the Customer's subscriptions and refuses while one Stripe lists still bills" do
    admin = User.create!(email_address: "admin@example.test", password: PASSWORD, verified_at: Time.current, role: "admin")
    session = UserSession.lookup(UserSession.issue(admin, "browser"), "browser")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    list = list_subscriptions([subscription_object("sub_old", plan: "pro")])
    assert_equal :subscription_running, AdminChange.delete!(session, @user, EMAIL)
    assert_requested list, times: 1
    assert User.exists?(@user.id)
  end

  test "owner and admin deletion refuse a cancel_at_period_end subscription with a pending_update (ADR 0053)" do
    subscribe(cancel_at_period_end: true)
    pending_switch = subscription_object("sub_test_false", plan: "plus", cancel_at_period_end: true, customer: "cus_test_false")
      .merge(pending_update: { expires_at: 23.hours.from_now.to_i, cancel_at_period_end: false })
    list = list_subscriptions([pending_switch])

    delete_natively
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_kept

    admin = User.create!(email_address: "admin@example.test", password: PASSWORD, verified_at: Time.current, role: "admin")
    session = UserSession.lookup(UserSession.issue(admin, "browser"), "browser")
    assert_equal :subscription_running, AdminChange.delete!(session, @user, EMAIL)
    assert_requested list, times: 2
    assert_kept
  end

  test "every status Stripe may still bill refuses the deletion, on any page of the list" do
    [
      { status: "active" }, { status: "trialing" }, { status: "past_due" }, { status: "unpaid" }, { status: "paused" },
      { status: "incomplete" }, { status: "incomplete", cancel_at_period_end: true },
      { status: "past_due", cancel_at_period_end: true }, { status: "unpaid", cancel_at_period_end: true },
      { status: "active", cancel_at: PERIOD_END + 10.days, period_end: PERIOD_END }
    ].each do |attributes|
      StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
      list = list_subscriptions([subscription_object("sub_test_1", plan: "pro", status: "canceled")],
        [subscription_object("sub_test_2", plan: "pro", **attributes)])
      delete_natively
      assert_requested list, times: 2
      assert_listed_with_query("cus_test_1", times: 2)
      assert_requested :get, "#{StripeStub::API}/subscriptions",
        query: { "customer" => "cus_test_1", "status" => "all", "limit" => "100", "starting_after" => "sub_test_1" }, times: 1
      assert_refused_as_running
      WebMock::RequestRegistry.instance.reset!
      remove_request_stub(list)
      StripeCustomer.delete_all
    end
  end

  test "subscriptions Stripe lists as ended or set to end let the deletion go" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    list = list_subscriptions([subscription_object("sub_test_1", plan: "pro", status: "canceled"),
      subscription_object("sub_test_2", plan: "pro", status: "incomplete_expired"),
      subscription_object("sub_test_4", plan: "pro", cancel_at_period_end: true),
      subscription_object("sub_test_5", plan: "pro", status: "trialing", cancel_at: PERIOD_END, period_end: PERIOD_END)])
    delete_natively
    assert_requested list, times: 1
    assert_response :no_content
    assert_empty User.all
    assert_not_requested :post, /stripe\.com/
  end

  test "a list Stripe cannot answer refuses the deletion as retryable" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    [[{ error: { type: "api_error", message: "made-up outage" } }, 500],
      [{ error: { type: "invalid_request_error", code: "parameter_invalid", message: "made-up refusal" } }, 400],
      [{ error: { type: "invalid_request_error", code: "resource_missing", param: "id", message: "made-up" } }, 404]].each do |body, status|
      list = stub_stripe(:get, "/subscriptions", body, status: status)
      ENV["STRIPE_ACCOUNT_ID"] = "acct_test_1"
      stub_stripe(:get, "/account", { id: "acct_test_1", object: "account" })
      delete_natively
      assert_requested list, at_least_times: 1
      assert_response :service_unavailable
      assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
      assert User.exists?(@user.id)
      remove_request_stub(list)
    end
  ensure
    ENV.delete("STRIPE_ACCOUNT_ID")
  end

  # Review probe P1: the session is gone, and the older of two running
  # subscriptions still bills while the newer one, which the row keeps, is
  # set to end.
  test "a session Stripe does not hold refuses while any listed subscription bills, not only the one the row keeps" do
    complete_without_subscription
    missing_session
    billed = subscription_object("sub_old", plan: "pro", created: Time.utc(2026, 11, 1))
    ending = subscription_object("sub_new", plan: "pro", created: Time.utc(2026, 11, 20), cancel_at_period_end: true)
    list_subscriptions([billed, ending])
    stub_stripe(:get, "/subscriptions/sub_old", billed)
    stub_stripe(:get, "/subscriptions/sub_new", ending)
    2.times do
      delete_natively
      assert_refused_as_running
    end
  end

  # Review probe P2: a row the first deletion wrote must not hide the other
  # completion, whose read failed, from the retry.
  test "a completion recorded by a failed deletion does not hide another one from the retry" do
    complete_without_subscription.update_columns(created_at: 2.minutes.ago)
    second = CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_2",
      expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_1"))
    stub_stripe(:get, "/subscriptions/sub_1", subscription_object("sub_1", plan: "pro", status: "canceled"))
    failed = stripe_json({ error: { type: "api_error", message: "made-up outage" } }, status: 500)
    found = stripe_json(checkout_object("cs_test_2", status: "complete", subscription: "sub_2"))
    up = false
    read = stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/checkout/sessions/cs_test_2(\?.*)?\z})
      .to_return { up ? found : failed }
    stub_stripe(:get, "/subscriptions/sub_2", subscription_object("sub_2", plan: "pro"))
    list_subscriptions([])
    delete_natively
    assert_response :service_unavailable
    assert_equal "sub_1", CheckoutAttempt.find_by!(stripe_session_id: "cs_test_1").stripe_subscription_id
    assert_nil second.reload.stripe_subscription_id
    WebMock::RequestRegistry.instance.reset!

    up = true
    delete_natively
    assert_requested read, at_least_times: 1
    assert_refused_as_running
    assert_equal "sub_2", second.reload.stripe_subscription_id
  end

  test "an ended subscription row does not hide a completion whose subscription the attempt does not name" do
    subscribe(status: "canceled", ended_at: 1.day.ago, stripe_subscription_id: "sub_test_0")
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_1",
      expires_at: 1.day.from_now)
    read = stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete").merge(customer: "cus_test_false"))
    list_subscriptions([])
    delete_natively
    assert_requested read, at_least_times: 1
    assert_response :service_unavailable
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
  end

  test "a completion whose attempt names its subscription is not read again" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_1",
      expires_at: 1.day.from_now, stripe_subscription_id: "sub_test_1")
    list = list_subscriptions([subscription_object(plan: "pro", status: "canceled")])
    delete_natively
    assert_requested list, times: 1
    assert_not_requested :get, %r{/checkout/sessions/}
    assert_response :no_content
  end

  test "only a 404 resource_missing answer counts as a session Stripe does not hold" do
    [
      [404, { type: "invalid_request_error", message: "made-up not found" }],
      [400, { type: "invalid_request_error", code: "resource_missing", param: "id", message: "made-up" }],
      [400, { type: "invalid_request_error", code: "parameter_invalid", message: "made-up" }]
    ].each do |status, error|
      attempt = complete_without_subscription
      read = stub_stripe(:get, "/checkout/sessions/cs_test_1", { error: error }, status: status)
      list_subscriptions([])
      delete_natively
      assert_requested read, at_least_times: 1
      assert_response :service_unavailable
      assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
      assert_equal "complete", attempt.reload.status
      assert User.exists?(@user.id)
      WebMock::RequestRegistry.instance.reset!
      CheckoutAttempt.delete_all
      StripeCustomer.delete_all
    end
  end

  test "a missing Customer counts only when Stripe says the customer parameter names nothing" do
    [
      [400, { type: "invalid_request_error", code: "resource_missing", param: "price", message: "made-up" }],
      [400, { type: "invalid_request_error", code: "parameter_invalid", param: "customer", message: "made-up" }]
    ].each do |status, error|
      _, list = customer_missing
      remove_request_stub(list)
      list = stub_stripe(:get, "/subscriptions", { error: error }, status: status)
      assert_customer_missing_refused(list)
      WebMock::RequestRegistry.instance.reset!
      CheckoutAttempt.delete_all
      StripeCustomer.delete_all
    end
  end

  # Customer bindings are removed only with their account, so a completed
  # attempt without one is a database nobody should have: refuse, and let an
  # operator look, rather than guess that nothing bills.
  test "a completed Checkout with no Customer binding refuses as retryable" do
    CheckoutAttempt.create!(user: @user, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_1",
      expires_at: 1.day.from_now)
    [-> { missing_session }, -> { stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1")) }].each do |answers|
      answers.call
      delete_natively
      assert_response :service_unavailable
      assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
      assert_equal "complete", CheckoutAttempt.sole.status
      assert User.exists?(@user.id)
    end
  end

  # The deletion trusts a list only from the expected Stripe account, when
  # STRIPE_ACCOUNT_ID names one: read once per deletion, before any list is
  # relied on, empty or not.
  def expect_account(expected, reply = { id: "acct_test_1", object: "account" }, status = 200)
    @saved_environment["STRIPE_ACCOUNT_ID"] = ENV["STRIPE_ACCOUNT_ID"] unless @saved_environment.key?("STRIPE_ACCOUNT_ID")
    expected ? ENV["STRIPE_ACCOUNT_ID"] = expected : ENV.delete("STRIPE_ACCOUNT_ID")
    stub_stripe(:get, "/account", reply, status: status)
  end

  test "a list from the expected Stripe account lets the deletion go, after one account read" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    read = expect_account("acct_test_1")
    list = list_subscriptions([])
    delete_natively
    assert_deleted_after_listing(list)
    assert_requested read, times: 1
  end

  test "an empty list from another Stripe account refuses the deletion as retryable" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    read = expect_account("acct_test_other")
    list_subscriptions([])
    delete_natively
    assert_requested read, times: 1
    assert_response :service_unavailable
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)

    # A mismatch is not kept: the next deletion reads the account again.
    delete_natively
    assert_requested read, times: 2
    assert_response :service_unavailable
  end

  test "a Stripe account that cannot be read refuses the deletion as retryable when one is expected" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    read = expect_account("acct_test_1", { error: { type: "api_error", message: "made-up outage" } }, 500)
    list_subscriptions([])
    delete_natively
    assert_requested read, at_least_times: 1
    assert_response :service_unavailable
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
  end

  # Stripe's answer to a restricted key without the Accounts Read
  # permission (sandbox check of 2026-12-06).
  test "a key that may not read its Stripe account refuses the deletion as retryable when one is expected" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    read = expect_account("acct_test_1", { error: { type: "invalid_request_error", code: "more_permissions_required",
      message: "made-up: this key needs the Accounts Read permission" } }, 403)
    list_subscriptions([])
    delete_natively
    assert_requested read, times: 1
    assert_response :service_unavailable
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
  end

  test "with no expected Stripe account the list is trusted and the account is not read" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    read = expect_account(nil)
    list = list_subscriptions([])
    delete_natively
    assert_deleted_after_listing(list)
    assert_not_requested read
  end

  # A service on a sandbox key, or on none, cannot list a live Customer's
  # subscriptions, so the deletion waits for live keys, as for a live
  # Checkout, even when the live row is set to end.
  test "a live Customer refuses the deletion while the service is not on live keys" do
    StripeCustomer.create!(user: @user, livemode: true, customer_id: "cus_live_1")
    Subscription.create!(user: @user, livemode: true, stripe_subscription_id: "sub_live_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", cancel_at_period_end: true, current_period_end: PERIOD_END)
    [-> {}, -> { ENV.delete("STRIPE_SECRET_KEY") }, -> { StripeStub.environment.each_key { |name| ENV.delete(name) } }].each do |key_state|
      key_state.call
      delete_natively
      assert_response :service_unavailable
      assert_equal "billing_unavailable", response.parsed_body.fetch("code")
      assert_equal User::LIVE_CHECKOUT_OPEN, response.parsed_body.fetch("error")
      assert_equal "3600", response.headers["Retry-After"]
      assert User.exists?(@user.id)
      assert_empty AccountDeletionNotice.all
      assert_not_requested :any, /stripe\.com/
    end
  end

  test "a live Customer is listed once the service is on live keys" do
    StripeCustomer.create!(user: @user, livemode: true, customer_id: "cus_live_1")
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    list = list_subscriptions([subscription_object("sub_live_1", customer: "cus_live_1")])
    delete_natively
    assert_requested list, times: 1
    assert_listed_with_query("cus_live_1")
    assert_refused_as_running
  end

  # A matching account read is kept for ten minutes per process, for the key
  # in use: further deletions in that time make no account call.
  test "the expected Stripe account is read once for ten minutes, and again after that or with another key" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    read = expect_account("acct_test_1")
    list_subscriptions([subscription_object(plan: "pro")])
    delete_natively
    assert_refused_as_running
    delete_natively
    assert_refused_as_running
    assert_requested read, times: 1

    travel 11.minutes do
      delete_natively
      assert_refused_as_running
      assert_requested read, times: 2
    end

    ENV["STRIPE_SECRET_KEY"] = "sk_" + "test_" + SecureRandom.alphanumeric(32)
    delete_natively
    assert_refused_as_running
    assert_requested read, times: 3
  end

  test "a failed account read is not kept: the next deletion reads the account again" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    expect_account("acct_test_1")
    read = stub_request(:get, "#{StripeStub::API}/account")
      .to_return(stripe_json({ error: { type: "invalid_request_error", code: "more_permissions_required", message: "made-up" } }, status: 403))
      .then.to_return(stripe_json({ id: "acct_test_1", object: "account" }))
    list = list_subscriptions([])
    delete_natively
    assert_response :service_unavailable
    assert User.exists?(@user.id)
    delete_natively
    assert_requested read, times: 2
    assert_deleted_after_listing(list)
  end

  # A match is kept for the key, but counts only while it is the account
  # STRIPE_ACCOUNT_ID names now: a kept read of another account is read
  # again, not trusted.
  test "a kept account read counts only for the account expected now" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    read = expect_account("acct_test_1")
    list_subscriptions([subscription_object(plan: "pro")])
    delete_natively
    assert_refused_as_running
    assert_requested read, times: 1

    ENV["STRIPE_ACCOUNT_ID"] = "acct_test_other"
    delete_natively
    assert_requested read, times: 2
    assert_response :service_unavailable
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert User.exists?(@user.id)
  end

  PORTAL_URL = "https://billing.stripe.com/p/session/test_deletion".freeze
  PORTAL = "#{StripeStub::API}/billing_portal/sessions".freeze

  # The row keeps the newer subscription, set to end; Stripe still bills an
  # older one. Subscription's Cancel and the admin's End at period end act
  # on the row, so the refusal says how to reach Stripe's billing portal.
  def bill_an_older_subscription
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_new", stripe_created_at: Time.utc(2026, 11, 20),
      plan: "pro", status: "active", cancel_at_period_end: true, current_period_end: PERIOD_END)
    list_subscriptions([subscription_object("sub_new", plan: "pro", created: Time.utc(2026, 11, 20), cancel_at_period_end: true),
      subscription_object("sub_old", plan: "pro", created: Time.utc(2026, 11, 1))])
  end

  def portal_form
    Nokogiri::HTML(response.body).css("form").find { |form| form["action"] == "/account_deletion/portal" }
  end

  def open_portal_from(form)
    post "/account_deletion/portal", params: { authenticity_token: form.at_css('input[name="authenticity_token"]')["value"] }
  end

  test "the web refusal for a subscription only Stripe lists opens Stripe's billing portal at its front page" do
    bill_an_older_subscription
    @saved_environment["STRIPE_PORTAL_CONFIGURATION"] = ENV["STRIPE_PORTAL_CONFIGURATION"]
    ENV["STRIPE_PORTAL_CONFIGURATION"] = "bpc_test_deletion"
    # A configuration that lets the customer change their email still
    # opens (FR-022): the drift is set back on customer.updated.
    stub_stripe(:get, "/billing_portal/configurations/bpc_test_deletion", { id: "bpc_test_deletion",
      object: "billing_portal.configuration", active: true,
      features: { customer_update: { enabled: true, allowed_updates: %w[name email address phone] } } })
    stub_stripe(:post, "/billing_portal/sessions", { id: "bps_test_1", object: "billing_portal.session", url: PORTAL_URL })
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_response :conflict
    assert_select "[role=status]", User::SUBSCRIPTION_RUNNING_WEB
    assert_not_requested :post, PORTAL
    form = portal_form
    assert form, "the refusal offers Stripe's billing portal"

    open_portal_from(form)
    assert_response :success
    assert_select "meta[http-equiv=refresh][content=?]", "0;url=#{PORTAL_URL}"
    assert_select "a[href=?]", PORTAL_URL
    assert_requested(:post, PORTAL, times: 1) do |request|
      fields = stripe_form(request)
      fields == { "customer" => "cus_test_1", "return_url" => "https://accounts.example.test/subscription/return",
        "configuration" => "bpc_test_deletion" } && request.headers["Idempotency-Key"].to_s.start_with?("portal-")
    end
    # Nothing is cancelled: the owner chooses in the portal.
    assert_not_requested :post, %r{/subscriptions}
    assert_not_requested :delete, /stripe\.com/
    assert User.exists?(@user.id)
    assert_equal "sub_new", Subscription.sole.stripe_subscription_id
  end

  test "the native refusal says that Stripe's billing portal opens from the web deletion page" do
    bill_an_older_subscription
    delete_natively
    assert_refused_as_running
    assert_equal User::SUBSCRIPTION_RUNNING, response.parsed_body.fetch("error")
    assert_match(/billing portal/, User::SUBSCRIPTION_RUNNING)
    assert_match(/Delete account/, User::SUBSCRIPTION_RUNNING)
  end

  test "the deletion page's portal needs a browser session, a Customer and Stripe, and says so" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", current_period_end: PERIOD_END)
    post "/account_deletion/portal", as: :json, headers: { "Authorization" => "Bearer #{@native}", "Accept" => "application/json" }
    assert_response :not_acceptable

    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_response :conflict
    form = portal_form

    stub_stripe(:post, "/billing_portal/sessions", { error: { type: "api_error", message: "made-up outage" } }, status: 500)
    open_portal_from(form)
    assert_response :bad_gateway
    assert_select "[role=status]", AccountDeletionsController::PORTAL_FAILED

    StripeStub.environment.each_key { |name| ENV.delete(name) }
    open_portal_from(form)
    assert_response :service_unavailable
    assert_select "[role=status]", AccountDeletionsController::PORTAL_FAILED

    ENV.update(StripeStub.environment)
    StripeCustomer.delete_all
    open_portal_from(form)
    assert_response :conflict
    assert_select "[role=status]", AccountDeletionsController::NO_PORTAL
    assert User.exists?(@user.id)

    UserSession.where(kind: "browser").delete_all
    open_portal_from(form)
    assert_redirected_to "/session/new"
  end

  # A first payment that can still be made: the app shows no subscription
  # to cancel, so the refusal says the subscription lapses if unpaid.
  test "an incomplete subscription refuses with a message that says its first payment is pending" do
    subscribe(status: "incomplete")
    delete_natively
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert_equal User::SUBSCRIPTION_PENDING, response.parsed_body.fetch("error")
    assert_match(/first payment/, User::SUBSCRIPTION_PENDING)
    assert_match(/about a day/, User::SUBSCRIPTION_PENDING)
    assert_kept

    # Beside a subscription Stripe bills in full, the usual message stays.
    Subscription.create!(user: @user, livemode: true, stripe_subscription_id: "sub_live_1", stripe_created_at: Time.current,
      plan: "plus", status: "active", current_period_end: PERIOD_END)
    delete_natively
    assert_response :conflict
    assert_equal User::SUBSCRIPTION_RUNNING, response.parsed_body.fetch("error")
  end

  test "the plain deletion page offers no billing portal form" do
    subscribe(status: "canceled")
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    get "/account_deletion/new"
    assert_response :success
    assert_select "form[action=?]", "/account_deletion"
    assert_nil portal_form, "no refusal, so no portal form"
    assert_select "form[action=?]", "/account_deletion/portal", count: 0
    assert_select "input[value=?]", "Open Stripe's billing portal", count: 0
  end

  test "the web and admin refusals for an incomplete subscription say its first payment is pending" do
    subscribe(status: "incomplete")
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_response :conflict
    assert_select "[role=status]", User::SUBSCRIPTION_PENDING_WEB
    # Stripe may bill another subscription that has no row, so this refusal
    # offers the billing portal too.
    assert portal_form, "the pending refusal offers Stripe's billing portal"
    assert_no_match(/then delete your account/, User::SUBSCRIPTION_PENDING)
    assert_match(/still refused/, User::SUBSCRIPTION_PENDING)
    assert_match(/still refused/, User::SUBSCRIPTION_PENDING_WEB)
    # The page already has the button and the portal form, so the web text
    # does not tell the owner to sign in and choose Delete account again;
    # the JSON and the Mac keep their own text.
    [User::SUBSCRIPTION_RUNNING_WEB, User::SUBSCRIPTION_PENDING_WEB].each do |text|
      assert_no_match(/sign in|choose Delete account/i, text)
      assert_match(/below/, text)
    end
    assert_match(/choose Delete account/, User::SUBSCRIPTION_RUNNING)
    assert_match(/choose Delete account/, User::SUBSCRIPTION_PENDING)

    admin = User.create!(email_address: "admin@example.test", password: PASSWORD, verified_at: Time.current, role: "admin")
    session = UserSession.lookup(UserSession.issue(admin, "browser"), "browser")
    assert_equal :subscription_pending, AdminChange.delete!(session, @user, EMAIL)
    assert User.exists?(@user.id)
  end

  test "a concurrent switch entering pending_update after the first list forces a re-list and refuses deletion" do
    subscribe(cancel_at_period_end: true)
    ending = subscription_object("sub_test_false", customer: "cus_test_false", plan: "plus",
      cancel_at_period_end: true, period_end: PERIOD_END)
    pending = ending.merge(pending_update: {
      expires_at: 23.hours.from_now.to_i,
      subscription_items: [{ id: "si_test_1", price: { id: StripeStub::PRICES.fetch("pro") } }]
    })
    calls = 0
    list = stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/subscriptions\?.*\z}).to_return do
      calls += 1
      if calls == 1
        # A concurrent switch commits Sync.apply! while the first list is
        # running: sync_version advances while the local row still looks ending.
        Billing::Sync.apply!(Stripe::Subscription.construct_from(pending))
        stripe_json({ object: "list", url: "/v1/subscriptions", has_more: false, data: [ending] })
      else
        stripe_json({ object: "list", url: "/v1/subscriptions", has_more: false, data: [pending] })
      end
    end

    delete_natively
    assert_requested list, times: 2
    assert_refused_as_running
    assert_equal User::SUBSCRIPTION_RUNNING, response.parsed_body.fetch("error")
    assert_equal 1, Subscription.sole.sync_version
    assert_kept
  end

  test "repeated concurrent subscription syncs bound deletion retries and answer billing_unavailable" do
    subscribe(cancel_at_period_end: true)
    ending = subscription_object("sub_test_false", customer: "cus_test_false", plan: "plus",
      cancel_at_period_end: true, period_end: PERIOD_END)
    list = stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/subscriptions\?.*\z}).to_return do
      Billing::Sync.apply!(Stripe::Subscription.construct_from(ending))
      stripe_json({ object: "list", url: "/v1/subscriptions", has_more: false, data: [ending] })
    end

    delete_natively
    assert_requested list, times: User::SUBSCRIPTION_LISTS
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert_equal User::BILLING_UNAVAILABLE, response.parsed_body.fetch("error")
    assert_kept
  end
end
