require "test_helper"

class BillingSyncHistoryTest < ActiveSupport::TestCase
  include StripeStub

  setup do
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    @binding = StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
  end

  test "a stale read is retried before it records billing history" do
    current = subscription_object
    ended = subscription_object(status: "canceled")
    reads = 0
    stub_stripe(:get, "/subscriptions/sub_test_1") do
      reads += 1
      if reads == 1
        Billing::Sync.apply!(Stripe::Subscription.construct_from(current))
        ended
      else
        current
      end
    end

    Billing::Sync.subscription!("sub_test_1", binding: @binding)
    assert_equal 2, reads
    assert_equal "active", Subscription.for(@user).status
    assert_equal ["started"], BillingActivity.where(user: @user).pluck(:kind)
  end

  test "a completed Checkout cannot attribute another bound customer's subscription to either owner" do
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    StripeCustomer.create!(user: other, livemode: false, customer_id: "cus_other")
    attempt = CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_test_1")
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(customer: "cus_other"))

    Billing::Sync.checkout_session!("cs_test_1")
    assert_equal "open", attempt.reload.status
    assert_empty BillingActivity.where(user: [@user, other])
    assert_empty Subscription.where(user: [@user, other])
  end
end
