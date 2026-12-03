require "test_helper"

# Billing calls that meet at the same moment, each on its own connection to
# PostgreSQL, with Stripe stubbed at the HTTP layer (ADR 0023, FR-011).
class BillingRaceTest < ActiveSupport::TestCase
  include StripeStub

  self.use_transactional_tests = false

  # Seconds any step may wait for another thread before the test fails.
  WAIT = 10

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

  # The next item of the queue, or a failure instead of a hung suite.
  def take(queue, what)
    item = queue.pop(timeout: WAIT)
    raise Minitest::Assertion, "timed out waiting for #{what}" if item.nil?

    item
  end

  # The thread's result, or a failure when it does not finish in time.
  def finish(thread)
    flunk "a thread did not finish within #{WAIT} s" unless thread.join(WAIT)
    thread.value
  end

  # Reads what the other connections committed, not the test's query cache.
  def fresh(&) = ActiveRecord::Base.uncached(&)

  # Waits until another connection waits for a lock.
  def await_lock_wait
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT
    query = "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND datname = current_database()"
    until fresh { ActiveRecord::Base.connection.select_value(query) }.positive?
      flunk "no connection waited for a lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  def stripe_event(type, object = { id: "sub_test_1", object: "subscription" })
    Stripe::Event.construct_from(JSON.parse(event_payload(type, object)))
  end

  # Stubs the GET of the path so that its first read (after `skip` reads)
  # signals `started`, waits for `release`, and answers `slow`; every other
  # read answers `current`.
  def stub_slow_read(path, slow:, current:, started:, release:, skip: 0)
    reads = 0
    counter = Mutex.new
    stub_stripe(:get, path) do
      if counter.synchronize { reads += 1 } == skip + 1
        started << true
        take(release, "the test to release the slow read")
        slow
      else
        current
      end
    end
  end

  test "two Checkout requests at once for one plan open one session, and both answer it" do
    stub_stripe(:post, "/customers", customer_object)
    created = Queue.new
    release = Queue.new
    create = stub_stripe(:post, "/checkout/sessions") do
      created << true
      take(release, "the test to release the create")
      checkout_object("cs_test_1")
    end
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))

    first = concurrently { |user| Billing::Checkout.open(user, "plus") }
    begin
      take(created, "the first Checkout to reach Stripe")
      second = concurrently { |user| Billing::Checkout.open(user, "plus") }
      # The second request waits for the account's row lock while Stripe
      # is still creating the first session.
      await_lock_wait
    ensure
      release << true
    end

    urls = [first, second].map { |thread| finish(thread).url }
    assert_equal ["https://checkout.stripe.com/c/pay/cs_test_1"] * 2, urls
    assert_requested create, times: 1
    assert_equal [["open", "cs_test_1"]], fresh { CheckoutAttempt.where(user: @user).pluck(:status, :stripe_session_id) }
  end

  test "two deliveries at once for one subscription settle to Stripe's later state" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    started = Queue.new
    release = Queue.new
    # The first delivery read Stripe before the payment went through, and
    # is slow to answer.
    stub_slow_read("/subscriptions/sub_test_1", slow: subscription_object(status: "incomplete"),
      current: subscription_object(status: "active"), started: started, release: release)

    slow = concurrently { Billing::Webhook.handle(stripe_event("customer.subscription.created")) }
    begin
      take(started, "the slow delivery to read Stripe")
      assert_equal :handled, Billing::Webhook.handle(stripe_event("customer.subscription.updated"))
      assert_equal "active", fresh { Subscription.find_by!(user: @user).status }
    ensure
      release << true
    end
    assert_equal :handled, finish(slow)

    assert_equal "active", fresh { Subscription.find_by!(user: @user).status }
  end

  test "a read from before a cancel was undone and made again never replaces the cancel" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    started = Queue.new
    release = Queue.new
    # Stripe went cancel, un-cancel, cancel. The first read sets the
    # snapshot to the first cancel; the slow read saw the un-cancel; every
    # later read sees the second cancel, the same as the snapshot.
    stub_slow_read("/subscriptions/sub_test_1", slow: subscription_object(cancel_at_period_end: false),
      current: subscription_object(cancel_at_period_end: true), started: started, release: release, skip: 1)
    Billing::Sync.subscription!("sub_test_1")
    assert fresh { Subscription.find_by!(user: @user).cancel_at_period_end }

    slow = concurrently { Billing::Sync.subscription!("sub_test_1") }
    begin
      take(started, "the slow read")
      # Writes nothing new: Stripe is where the snapshot already is.
      Billing::Sync.subscription!("sub_test_1")
    ensure
      release << true
    end
    finish(slow)

    assert fresh { Subscription.find_by!(user: @user).cancel_at_period_end }, "the un-cancel read replaced Stripe's state"
  end

  test "a payment failure read before the payment went through never marks the paid subscription due" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)
    started = Queue.new
    release = Queue.new
    stub_slow_read("/invoices/in_test_1", slow: invoice_object(status: "open"), current: invoice_object(status: "paid"),
      started: started, release: release)
    invoice = { id: "in_test_1", object: "invoice" }

    failed = concurrently { Billing::Webhook.handle(stripe_event("invoice.payment_failed", invoice)) }
    begin
      take(started, "the failure delivery to read the invoice")
      assert_equal :handled, Billing::Webhook.handle(stripe_event("invoice.paid", invoice))
    ensure
      release << true
    end
    assert_equal :handled, finish(failed)

    row = fresh { Subscription.find_by!(user: @user) }
    assert_nil row.payment_due_by, "the paid invoice was marked due"
    assert_equal({ status: "active", plan: "plus", renews_on: "2027-01-15T00:00:00Z" }, row.state.except(:payment_method))
  end
end
