require "test_helper"
require_relative "../support/previous_release"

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

  # What a worker that exits raises through the code: not a StandardError,
  # so nothing rescues it and its open transaction is rolled back, as the
  # database does for a connection that goes away.
  class WorkerExit < Exception; end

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

  # Real subscription events name their Customer.
  def stripe_event(type, object = { id: "sub_test_1", object: "subscription", customer: "cus_test_1" })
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
    Billing::Webhook.handle(stripe_event("customer.subscription.updated"))
    assert fresh { Subscription.find_by!(user: @user).cancel_at_period_end }

    slow = concurrently { Billing::Webhook.handle(stripe_event("customer.subscription.updated")) }
    begin
      take(started, "the slow read")
      # Writes nothing new: Stripe is where the snapshot already is.
      Billing::Webhook.handle(stripe_event("customer.subscription.updated"))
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

  # A deploy stops the previous release's tasks before the new ones start
  # (infra/accounts/README.md, "Releases that change billing writes"),
  # because of the next two tests: this release sees a write of the
  # previous one in one order only, and nothing in the database can stop
  # the previous release from saving a read it made too early.
  test "a write by the previous release's code during this release's slow read is seen, and Stripe is read again" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    started = Queue.new
    release = Queue.new
    stub_slow_read("/subscriptions/sub_test_1", slow: subscription_object, current: subscription_object(cancel_at_period_end: true),
      started: started, release: release, skip: 1)
    Billing::Webhook.handle(stripe_event("customer.subscription.updated"))
    Subscription.where(user: @user).update_all(cancel_at_period_end: false)

    slow = concurrently { Billing::Webhook.handle(stripe_event("customer.subscription.updated")) }
    begin
      take(started, "this release's slow read")
      # The previous release reads the cancellation and writes it, without
      # counting the write in sync_version.
      PreviousRelease::Billing::Sync.subscription!("sub_test_1")
      assert_equal [true, 1], fresh { Subscription.where(user: @user).pick(:cancel_at_period_end, :sync_version) }
    ensure
      release << true
    end
    assert_equal :handled, finish(slow)

    assert fresh { Subscription.find_by!(user: @user).cancel_at_period_end }, "the cancellation was overwritten"
  end

  test "the previous release's code, running beside this release with billing on, saves its earlier read over a cancellation" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    started = Queue.new
    release = Queue.new
    # The previous release read the subscription before it was cancelled.
    stub_slow_read("/subscriptions/sub_test_1", slow: subscription_object, current: subscription_object(cancel_at_period_end: true),
      started: started, release: release)

    previous = concurrently { PreviousRelease::Billing::Sync.subscription!("sub_test_1") }
    begin
      take(started, "the previous release's slow read")
      assert_equal :handled, Billing::Webhook.handle(stripe_event("customer.subscription.updated"))
      assert fresh { Subscription.find_by!(user: @user).cancel_at_period_end }
    ensure
      release << true
    end
    finish(previous)

    # The hazard itself, which only a deploy without the overlap prevents.
    assert_not fresh { Subscription.find_by!(user: @user).cancel_at_period_end },
      "the previous release no longer overwrites: the deploy steps may be out of date"
  end

  test "a slow read of one subscription never restores it after another subscription replaced the snapshot" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    # B began after A and has also ended.
    stub_stripe(:get, "/subscriptions/sub_test_b", subscription_object("sub_test_b", status: "canceled", created: 1.hour.ago))
    started = Queue.new
    release = Queue.new
    # A: the slow read saw it active; Stripe has ended it since.
    stub_slow_read("/subscriptions/sub_test_a", slow: subscription_object("sub_test_a", created: 1.day.ago),
      current: subscription_object("sub_test_a", status: "canceled", created: 1.day.ago), started: started, release: release)
    event_a = stripe_event("customer.subscription.updated", { id: "sub_test_a", object: "subscription", customer: "cus_test_1" })

    slow = concurrently { Billing::Webhook.handle(event_a) }
    begin
      take(started, "the slow read of A")
      Billing::Webhook.handle(stripe_event("customer.subscription.deleted",
        { id: "sub_test_a", object: "subscription", customer: "cus_test_1" }))
      Billing::Webhook.handle(stripe_event("customer.subscription.deleted",
        { id: "sub_test_b", object: "subscription", customer: "cus_test_1" }))
      assert_equal "sub_test_b", fresh { Subscription.find_by!(user: @user).stripe_subscription_id }
    ensure
      release << true
    end
    assert_equal :handled, finish(slow)

    row = fresh { Subscription.find_by!(user: @user) }
    assert_equal "canceled", row.status, "the ended subscription #{row.stripe_subscription_id} was restored as #{row.status}"
  end

  test "reopening a paid Checkout while its completion webhook is in flight finishes both" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    attempt = CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_test_1",
      expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    started = Queue.new
    release = Queue.new
    stub_slow_read("/subscriptions/sub_test_1", slow: subscription_object, current: subscription_object,
      started: started, release: release)

    webhook = concurrently do
      Billing::Webhook.handle(stripe_event("checkout.session.completed", { id: "cs_test_1", object: "checkout.session" }))
    end
    begin
      # The webhook's transaction is open and waits on Stripe for the
      # subscription. It has taken no lock yet, so the reopen, which takes
      # the account's row lock and then writes the attempt, finishes while
      # the webhook still waits. A webhook that wrote the attempt before
      # this read would hold the attempt's row lock here: the reopen would
      # wait for it, and the webhook, released, for the account's row.
      take(started, "the completion webhook to read the subscription")
      reopen = concurrently { |user| Billing::Checkout.open(user, "plus") }
      assert_equal :subscribed, finish(reopen), "the reopen did not finish while the webhook waited on Stripe"
      assert_equal %w[complete active], fresh { [attempt.reload.status, Subscription.find_by!(user: @user).status] }
      assert webhook.alive?, "the webhook finished before the reopen ran beside it"
    ensure
      release << true
    end

    assert_equal :handled, finish(webhook)
    assert_equal "complete", fresh { attempt.reload.status }
    assert_equal "active", fresh { Subscription.find_by!(user: @user).status }
  end

  test "a worker that exits after Stripe created the session leaves its request, and the next call opens that one session" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.before_answer = -> { raise WorkerExit }

    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { Billing::Checkout.open(User.find(@user.id), "plus") }
    rescue WorkerExit
      :exited
    end
    assert_equal :exited, finish(worker)
    # Stripe has the session; the service has the request, committed
    # before Stripe was asked, and no attempt.
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
    request = fresh { CheckoutRequest.find_by!(user: @user) }
    assert_equal 0, fresh { CheckoutAttempt.where(user: @user).count }
    assert_equal [[request.idempotency_key, StripeStub::PRICES["plus"]]],
      stripe_sessions.sent.map { |key, form| [key, form.dig("line_items", "0", "price")] }

    stripe_sessions.before_answer = nil
    opened = Billing::Checkout.open(User.find(@user.id), "plus")

    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", opened.url
    assert_equal ["cs_test_1"], stripe_sessions.created.keys, "a second session was created for the one purchase"
    assert_equal 1, stripe_sessions.sent.uniq.size, "the request was sent again with another key or other parameters"
    assert_equal [%w[open cs_test_1]], fresh { CheckoutAttempt.where(user: @user).pluck(:status, :stripe_session_id) }
    assert_equal 0, fresh { CheckoutRequest.where(user: @user).count }
  end

  test "a worker that exits before Stripe was asked leaves a request the next call sends for the first time" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions.before_arrival = -> { raise WorkerExit }

    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { Billing::Checkout.open(User.find(@user.id), "plus") }
    rescue WorkerExit
      :exited
    end
    assert_equal :exited, finish(worker)
    request = fresh { CheckoutRequest.find_by!(user: @user) }
    assert_empty stripe_sessions.created

    stripe_sessions.before_arrival = nil
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", Billing::Checkout.open(User.find(@user.id), "plus").url
    assert_equal [request.idempotency_key], stripe_sessions.sent.map(&:first)
    assert_equal 0, fresh { CheckoutRequest.where(user: @user).count }
  end

  test "two Checkout calls at once for different plans leave the later choice open, and the earlier call undoes nothing" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    stripe_sessions
    placed = Queue.new
    release = Queue.new
    earlier = nil
    # The earlier call stops once its request is committed, before it
    # asks Stripe: the later call runs whole in that gap.
    wait = -> { take(release, "the test to let the earlier call go on") }
    pause = lambda do |_request|
      next unless Thread.current == earlier

      placed << true
      wait.call
    end
    CheckoutRequest.after_commit(pause, on: :create)

    started = Queue.new
    earlier = Thread.new do
      take(started, "the test to start the earlier call")
      ActiveRecord::Base.connection_pool.with_connection { Billing::Checkout.open(User.find(@user.id), "plus") }
    rescue Billing::Checkout::Busy => error
      error
    end
    started << true
    begin
      take(placed, "the earlier call to commit its request")
      later = Billing::Checkout.open(User.find(@user.id), "pro")
      assert_equal ["https://checkout.stripe.com/c/pay/cs_test_2", "pro"], [later.url, later.plan]
    ensure
      release << true
    end

    assert_kind_of Billing::Checkout::Busy, finish(earlier)
    # The earlier request's session was learned and expired by the later
    # call; the later call's session is the one left, and it is open.
    assert_equal({ "cs_test_1" => %w[plus expired], "cs_test_2" => %w[pro open] },
      stripe_sessions.created.transform_values { |session| [session.dig(:metadata, "plan"), session[:status]] })
    assert_equal [%w[cs_test_1 expired], %w[cs_test_2 open]],
      fresh { CheckoutAttempt.where(user: @user).order(:id).pluck(:stripe_session_id, :status) }
    assert_equal 0, fresh { CheckoutRequest.where(user: @user).count }
  ensure
    CheckoutRequest.reset_callbacks(:commit)
  end

  test "an earlier call that recorded a pending request's session does not expire the Checkout a later call opened" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    stripe_sessions
    # A Checkout request of an earlier call whose answer was lost.
    CheckoutRequest.place!(@user, "plus", StripeCustomer.for(@user))
    recorded = Queue.new
    release = Queue.new
    earlier = nil
    paused = false
    # The earlier call stops once it has recorded the request's session,
    # before its next step: the later call runs whole in that gap.
    wait = -> { take(release, "the test to let the earlier call go on") }
    pause = lambda do |_attempt|
      next unless Thread.current == earlier && !paused

      paused = true
      recorded << true
      wait.call
    end
    CheckoutAttempt.after_commit(pause, on: :create)

    started = Queue.new
    earlier = Thread.new do
      take(started, "the test to start the earlier call")
      ActiveRecord::Base.connection_pool.with_connection { Billing::Checkout.open(User.find(@user.id), "plus") }
    rescue Billing::Checkout::Busy => error
      error
    end
    started << true
    begin
      take(recorded, "the earlier call to record the request's session")
      later = Billing::Checkout.open(User.find(@user.id), "pro")
      assert_equal ["https://checkout.stripe.com/c/pay/cs_test_2", "pro"], [later.url, later.plan]
    ensure
      release << true
    end

    assert_kind_of Billing::Checkout::Busy, finish(earlier)
    # The page the later call answered is still open.
    assert_equal({ "cs_test_1" => %w[plus expired], "cs_test_2" => %w[pro open] },
      stripe_sessions.created.transform_values { |session| [session.dig(:metadata, "plan"), session[:status]] })
    assert_equal [%w[cs_test_1 expired], %w[cs_test_2 open]],
      fresh { CheckoutAttempt.where(user: @user).order(:id).pluck(:stripe_session_id, :status) }
  ensure
    CheckoutAttempt.reset_callbacks(:commit)
  end

  test "a Cancel that claimed a pending request leaves the Checkout a later call opened in between" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    stripe_sessions
    # A Checkout request of an earlier call whose answer was lost.
    CheckoutRequest.place!(@user, "plus", StripeCustomer.for(@user))
    committed = Queue.new
    release = Queue.new
    cancel = nil
    paused = false
    # Cancel stops after the first step that commits something for the
    # request: the later call runs whole in that gap.
    wait = -> { take(release, "the test to let Cancel go on") }
    pause = lambda do |_row|
      next unless Thread.current == cancel && !paused

      paused = true
      committed << true
      wait.call
    end
    CheckoutRequest.after_commit(pause, on: :update)
    CheckoutAttempt.after_commit(pause, on: :create)

    started = Queue.new
    cancel = Thread.new do
      take(started, "the test to start Cancel")
      ActiveRecord::Base.connection_pool.with_connection { Billing::Checkout.cancel(User.find(@user.id)) }
    end
    started << true
    begin
      take(committed, "Cancel to commit its first step")
      later = Billing::Checkout.open(User.find(@user.id), "pro")
      assert_equal ["https://checkout.stripe.com/c/pay/cs_test_2", "pro"], [later.url, later.plan]
    ensure
      release << true
    end
    finish(cancel)

    # The page the later call answered is still open.
    assert_equal({ "cs_test_1" => %w[plus expired], "cs_test_2" => %w[pro open] },
      stripe_sessions.created.transform_values { |session| [session.dig(:metadata, "plan"), session[:status]] })
    assert_equal [%w[cs_test_1 expired], %w[cs_test_2 open]],
      fresh { CheckoutAttempt.where(user: @user).order(:id).pluck(:stripe_session_id, :status) }
  ensure
    CheckoutRequest.reset_callbacks(:commit)
    CheckoutAttempt.reset_callbacks(:commit)
  end

  test "deletion's close and a Checkout call that learn one request's session at once record it once" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    request = CheckoutRequest.place!(@user, "plus", StripeCustomer.for(@user))
    # Stripe created the request's session, and the answer was lost.
    stripe_sessions
    Billing.client.v1.checkout.sessions.create(request.params, { idempotency_key: request.idempotency_key })
    listed = Queue.new
    release = Queue.new
    close = nil
    stripe_sessions.after_list = lambda do
      next unless Thread.current == close

      listed << true
      take(release, "the test to release the close's list")
    end

    # The close holds no lock while Stripe answers it.
    started = Queue.new
    close = Thread.new do
      take(started, "the test to start the close")
      ActiveRecord::Base.connection_pool.with_connection { Billing::Checkout.close(User.find(@user.id)) }
    end
    started << true
    begin
      take(listed, "the close's list to be read")
      opened = Billing::Checkout.open(User.find(@user.id), "plus")
      assert_equal "https://checkout.stripe.com/c/pay/cs_test_1", opened.url
      assert_equal [%w[open cs_test_1]], fresh { CheckoutAttempt.where(user: @user).pluck(:status, :stripe_session_id) }
      assert close.alive?, "the close finished before the Checkout call ran beside it"
    ensure
      release << true
    end
    finish(close)

    assert_equal ["cs_test_1"], stripe_sessions.created.keys
    assert_equal [request.idempotency_key], stripe_sessions.sent.map(&:first).uniq
    assert_equal "expired", stripe_sessions.created.fetch("cs_test_1").fetch(:status)
    assert_equal [%w[expired cs_test_1]], fresh { CheckoutAttempt.where(user: @user).pluck(:status, :stripe_session_id) }
    assert_not fresh { Billing::Checkout.unsettled?(User.find(@user.id)) }
  end

  test "deletion's Checkout close holds no lock while Stripe answers, and a subscription written under every read keeps it open" do
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    attempt = CheckoutAttempt.create!(user: @user, livemode: false, plan: "plus", stripe_session_id: "cs_test_1",
      expires_at: 1.day.from_now)
    Subscription.create!(user: @user, livemode: false, stripe_subscription_id: "sub_test_1", stripe_created_at: Time.current,
      plan: "plus", status: "incomplete_expired")
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    writes = 0
    stub_stripe(:get, "/subscriptions/sub_test_1") do
      # Another delivery, on a connection of its own, writes the snapshot
      # while this read waits for Stripe; it never waits for a lock.
      writer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.connection.execute("SET lock_timeout = '2s'")
          User.transaction do
            User.lock.find(@user.id)
            Subscription.where(user: @user).update_all("sync_version = sync_version + 1")
          end
        ensure
          ActiveRecord::Base.connection.execute("RESET lock_timeout")
        end
      end
      finish(writer)
      writes += 1
      subscription_object
    end

    assert_equal :billing_unavailable, User.deleting(User.find(@user.id)) { User.delete_now(User.find(@user.id)) { true } }
    assert_equal Billing::Sync::READS, writes
    assert_equal "open", fresh { attempt.reload.status }
    assert_equal "incomplete_expired", fresh { Subscription.find_by!(user: @user).status }
    assert User.exists?(@user.id)
  end
end
