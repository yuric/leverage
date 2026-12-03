require "test_helper"

# Billing calls that meet at the same moment, each on its own connection to
# PostgreSQL, with Stripe stubbed at the HTTP layer (ADR 0023, FR-011).
class BillingRaceTest < ActiveSupport::TestCase
  include StripeStub

  self.use_transactional_tests = false

  setup do
    @user = User.create!(email_address: "#{SecureRandom.uuid}@example.test", password: "example secure passphrase",
      verified_at: Time.current)
  end

  teardown do
    User.where(id: @user.id).destroy_all
    StripeEvent.delete_all
  end

  # Runs the block on a connection of its own, with an account object of
  # its own.
  def concurrently
    Thread.new { ActiveRecord::Base.connection_pool.with_connection { yield User.find(@user.id) } }
  end

  # Reads what the other connections committed, not the test's query cache.
  def fresh(&) = ActiveRecord::Base.uncached(&)

  # Waits until another connection waits for a lock.
  def await_lock_wait
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    query = "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND datname = current_database()"
    until fresh { ActiveRecord::Base.connection.select_value(query) }.positive?
      flunk "no connection waited for a lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  def stripe_event(type)
    Stripe::Event.construct_from(JSON.parse(event_payload(type, { id: "sub_test_1", object: "subscription" })))
  end

  test "two Checkout requests at once for one plan open one session, and both answer it" do
    stub_stripe(:post, "/customers", customer_object)
    created = Queue.new
    release = Queue.new
    create = stub_stripe(:post, "/checkout/sessions") do
      created << true
      release.pop
      checkout_object("cs_test_1")
    end
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))

    first = concurrently { |user| Billing::Checkout.open(user, "plus") }
    created.pop
    second = concurrently { |user| Billing::Checkout.open(user, "plus") }
    begin
      # The second request waits for the account's row lock while Stripe
      # is still creating the first session.
      await_lock_wait
    ensure
      release << true
    end

    urls = [first, second].map { |thread| thread.value.url }
    assert_equal ["https://checkout.stripe.com/c/pay/cs_test_1"] * 2, urls
    assert_requested create, times: 1
    assert_equal [["open", "cs_test_1"]], fresh { CheckoutAttempt.where(user: @user).pluck(:status, :stripe_session_id) }
  end

  test "two deliveries at once for one subscription settle to Stripe's later state" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    reads = 0
    counter = Mutex.new
    first_read = Queue.new
    release = Queue.new
    stub_stripe(:get, "/subscriptions/sub_test_1") do
      if counter.synchronize { reads += 1 } == 1
        # The first delivery read Stripe before the payment went through,
        # and is slow to answer.
        first_read << true
        release.pop
        subscription_object(status: "incomplete")
      else
        subscription_object(status: "active")
      end
    end

    slow = concurrently { Billing::Webhook.handle(stripe_event("customer.subscription.created")) }
    first_read.pop
    begin
      assert_equal :handled, Billing::Webhook.handle(stripe_event("customer.subscription.updated"))
      assert_equal "active", fresh { Subscription.find_by!(user: @user).status }
    ensure
      release << true
    end
    assert_equal :handled, slow.value

    assert_equal "active", fresh { Subscription.find_by!(user: @user).status }
  end
end
