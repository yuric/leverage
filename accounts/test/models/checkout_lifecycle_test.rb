require "test_helper"

class CheckoutLifecycleTest < ActiveSupport::TestCase
  include StripeStub

  setup do
    @user = User.create!(email_address: "member@example.test", password: "example secure passphrase", verified_at: Time.current)
    @binding = StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
  end

  test "a paid session recovered from a lost request blocks purchase and deletion until its subscription is verified" do
    request = CheckoutRequest.place!(@user, "plus", @binding)
    sessions = stripe_sessions
    Billing.client.v1.checkout.sessions.create(request.params, { idempotency_key: request.idempotency_key })
    sessions.complete("cs_test_1", subscription: nil)

    assert_equal :subscribed, Billing::Checkout.open(@user, "pro")
    attempt = CheckoutAttempt.sole
    assert_equal "open", attempt.status
    assert_empty CheckoutRequest.all
    assert_equal :billing_unavailable, User.deleting(@user) { User.delete_now(@user) { true } }
    assert_not_requested :post, "#{StripeStub::API}/checkout/sessions/cs_test_1/expire"

    sessions.complete("cs_test_1", subscription: "sub_test_1")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(customer: "cus_someone_else"))
    assert_equal :subscribed, Billing::Checkout.open(@user, "pro")
    assert_equal "open", attempt.reload.status
    assert_nil Subscription.for(@user)

    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    assert_equal :subscribed, Billing::Checkout.open(@user, "pro")
    assert_equal "complete", attempt.reload.status
    assert_equal "sub_test_1", Subscription.for(@user).stripe_subscription_id
    assert_equal [request.idempotency_key], sessions.sent.map(&:first).uniq
  end

  test "an ended paid Checkout permits one new purchase and reopens it on retry" do
    old = CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_old", status: "complete")
    sessions = stripe_sessions
    stub_stripe(:get, "/checkout/sessions/cs_old", checkout_object("cs_old", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(status: "canceled"))

    opened = Billing::Checkout.open(@user, "pro")
    assert_equal "pro", opened.plan
    assert_equal opened, Billing::Checkout.open(@user, "pro")
    assert_equal ["cs_test_1"], sessions.created.keys
    assert_equal "complete", old.reload.status
    assert_equal "canceled", Subscription.for(@user).status
  end

  test "a create for another customer keeps the request pending and never returns their page" do
    stub_stripe(:post, "/checkout/sessions", checkout_object("cs_foreign").merge(customer: "cus_elsewhere"))
    assert_raises(Billing::Checkout::Busy) { Billing::Checkout.open(@user, "plus") }
    request = CheckoutRequest.sole
    assert_empty CheckoutAttempt.all

    sessions = stripe_sessions
    opened = Billing::Checkout.open(@user, "plus")
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", opened.url
    assert_equal [request.idempotency_key], sessions.sent.map(&:first).uniq
  end

  test "a recorded session for another customer cannot be reopened or expired" do
    attempt = CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_mismatch",
      stripe_price_id: StripeStub::PRICES.fetch("plus"))
    stub_stripe(:get, "/checkout/sessions/cs_mismatch", checkout_object("cs_mismatch").merge(customer: "cus_elsewhere"))

    assert_raises(Billing::Checkout::Busy) { Billing::Checkout.open(@user, "plus") }
    assert_raises(Billing::Checkout::Busy) { Billing::Checkout.cancel(@user) }
    assert_equal :billing_unavailable, User.deleting(@user) { User.delete_now(@user) { true } }
    assert_equal "open", attempt.reload.status
    assert_not_requested :post, "#{StripeStub::API}/checkout/sessions/cs_mismatch/expire"
  end
end
