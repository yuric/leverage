require "test_helper"
require "rake"
require_relative "../support/previous_release"

# What a rollback to the previous release, and a later return to this one,
# do to purchases in flight (ADR 0023): the previous release's own code
# runs against the rows this release left, with Stripe stubbed at the HTTP
# layer.
class BillingRollbackTest < ActiveSupport::TestCase
  include StripeStub

  setup do
    @user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    stub_stripe(:post, "/customers", customer_object)
    # This release asked Stripe for a session, Stripe created cs_test_1,
    # and every answer was lost: the request is kept, and no response
    # carried the session's URL.
    stripe_sessions.before_answer = -> { raise Net::ReadTimeout }
    stripe_sessions.list_failure = Net::ReadTimeout
    assert_raises(Stripe::APIConnectionError) { Billing::Checkout.open(@user, "plus") }
    stripe_sessions.before_answer = stripe_sessions.list_failure = nil
    @request = CheckoutRequest.sole
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
    assert_equal 0, CheckoutAttempt.count
  end

  def statuses
    stripe_sessions.created.transform_values { |session| session.fetch(:status) }
  end

  # The previous release found the session to read by the attempt's id; a
  # request without one never reaches Stripe.
  def assert_no_session_read_without_an_id
    assert_not_requested :get, %r{/checkout/sessions/?\z}
    assert_not_requested :post, %r{/checkout/sessions//?expire\z}
  end

  test "the previous release never reads a Checkout request: it opens, reopens and cancels a session of its own" do
    opened = PreviousRelease::Billing::Checkout.open(@user, "plus")
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_2", opened.url
    attempt = CheckoutAttempt.sole
    assert_equal [%w[open cs_test_2], "checkout-attempt-#{attempt.id}-create"],
      [[attempt.status, attempt.stripe_session_id], stripe_sessions.sent.last.first]

    assert_equal opened, PreviousRelease::Billing::Checkout.open(@user, "plus")
    PreviousRelease::Billing::Checkout.cancel(@user)
    assert_equal({ "cs_test_1" => "open", "cs_test_2" => "expired" }, statuses)
    assert_equal "expired", attempt.reload.status
    assert_no_session_read_without_an_id
    # The request is as this release left it.
    assert_equal @request.attributes, CheckoutRequest.sole.attributes
  end

  test "the previous release with only a Checkout request cancels and closes nothing, and deletes the account with it" do
    PreviousRelease::Billing::Checkout.cancel(@user)
    PreviousRelease::Billing::Checkout.close(@user)
    assert_no_session_read_without_an_id
    assert_equal({ "cs_test_1" => "open" }, statuses)

    # Its deletion step: no open attempt, so it removes the billing rows it
    # knows and the account. The request goes through its foreign key.
    assert_nil CheckoutAttempt.open_for(@user)
    [StripeCustomer, Subscription, CheckoutAttempt].each { |model| model.where(user_id: @user.id).delete_all }
    assert_equal 1, User.where(id: @user.id).delete_all
    assert_equal 0, CheckoutRequest.count
  end

  test "back on this release, the previous release's open session is reopened and the request waits behind it" do
    PreviousRelease::Billing::Checkout.open(@user, "plus")

    opened = Billing::Checkout.open(@user, "plus")
    assert_equal "https://checkout.stripe.com/c/pay/cs_test_2", opened.url
    assert_equal @request.attributes, CheckoutRequest.sole.attributes
    assert_equal({ "cs_test_1" => "open", "cs_test_2" => "open" }, statuses)
    assert Billing::Checkout.unsettled?(@user)
  end

  test "back on this release, cancel expires the previous release's session and the request's" do
    PreviousRelease::Billing::Checkout.open(@user, "plus")

    Billing::Checkout.cancel(@user)
    assert_equal({ "cs_test_1" => "expired", "cs_test_2" => "expired" }, statuses)
    assert_equal [%w[cs_test_1 expired], %w[cs_test_2 expired]], CheckoutAttempt.order(:stripe_session_id).pluck(:stripe_session_id, :status)
    assert_equal 0, CheckoutRequest.count
    assert_not Billing::Checkout.unsettled?(@user)
  end

  test "back on this release, choosing another plan expires both sessions before opening the one for it" do
    PreviousRelease::Billing::Checkout.open(@user, "plus")

    opened = Billing::Checkout.open(@user, "pro")
    assert_equal ["https://checkout.stripe.com/c/pay/cs_test_3", "pro"], [opened.url, opened.plan]
    assert_equal({ "cs_test_1" => "expired", "cs_test_2" => "expired", "cs_test_3" => "open" }, statuses)
    assert_equal 0, CheckoutRequest.count
    assert_equal ["cs_test_3"], CheckoutAttempt.where(status: "open").pluck(:stripe_session_id)
  end

  test "back on this release, deletion expires both sessions before the account goes" do
    PreviousRelease::Billing::Checkout.open(@user, "plus")

    stub_stripe(:get, "/subscriptions", { object: "list", url: "/v1/subscriptions", has_more: false, data: [] })
    assert_equal :deleted, User.deleting(@user) { |listed_snapshot| User.delete_now(@user, listed_snapshot: listed_snapshot) { true } }
    assert_equal({ "cs_test_1" => "expired", "cs_test_2" => "expired" }, statuses)
    assert_not User.exists?(@user.id)
    assert_equal [0, 0], [CheckoutAttempt.count, CheckoutRequest.count]
  end

  # The step an operator runs with this release before the previous one is
  # started (infra/accounts/README.md, "Releases that change billing
  # writes"): no request is left for a release that cannot read one.
  test "closing every Checkout request before a rollback expires the sessions Stripe holds, and fails while a create may be on its way" do
    unsent = User.create!(email_address: "unsent@example.test", password: "example secure passphrase", verified_at: Time.current)
    young = CheckoutRequest.place!(unsent, "pro", StripeCustomer.create!(user: unsent, livemode: false, customer_id: "cus_test_2"))

    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:close_checkout_requests")
    error = assert_raises(SystemExit) { capture_io { Rake::Task["accounts:close_checkout_requests"].execute } }
    assert_not error.success?
    assert_equal({ "cs_test_1" => "expired" }, statuses)
    assert_equal [%w[cs_test_1 expired]], CheckoutAttempt.pluck(:stripe_session_id, :status)
    assert_equal [young.id], CheckoutRequest.pluck(:id)

    young.update_columns(updated_at: (Billing::Checkout::IN_FLIGHT + 1.second).ago)
    out, = capture_io { Rake::Task["accounts:close_checkout_requests"].execute }
    assert_match(/No Checkout request is pending/, out)
    assert_equal 0, CheckoutRequest.count
    assert_equal 1, stripe_sessions.sent.map(&:first).uniq.size, "the step asked Stripe for a session"

    # The previous release then deletes the account with nothing open.
    PreviousRelease::Billing::Checkout.close(@user)
    assert_equal({ "cs_test_1" => "expired" }, statuses)
  end

  # One owner whose close fails (Busy here: Stripe names another Customer on
  # a completed session) does not stop the others' requests from closing,
  # and the step still fails, so the operator does not go on.
  test "closing every Checkout request goes on past an owner whose close fails, and fails at the end" do
    # The first id there is, so find_each reaches this owner first.
    failing = User.create!(id: "00000000-0000-4000-8000-000000000001", email_address: "failing@example.test",
      password: "example secure passphrase", verified_at: Time.current)
    kept = CheckoutRequest.place!(failing, "pro", StripeCustomer.create!(user: failing, livemode: false, customer_id: "cus_test_9"))
    CheckoutAttempt.create!(user: failing, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_other",
      expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_other", checkout_object("cs_test_other", status: "complete", subscription: "sub_test_9"))

    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:close_checkout_requests")
    error = nil
    _, err = capture_io { error = assert_raises(SystemExit) { Rake::Task["accounts:close_checkout_requests"].execute } }
    assert_not error.success?
    assert_match(/could not be closed for 1 account/, err)
    assert_equal({ "cs_test_1" => "expired" }, statuses)
    assert_equal [kept.id], CheckoutRequest.pluck(:id)
  end

  # A Stripe error for one owner is no different: it is logged by class
  # alone, the others still close, and the step fails.
  test "closing every Checkout request goes on past an owner whose Stripe call fails, logging only the error class" do
    failing = User.create!(id: "00000000-0000-4000-8000-000000000001", email_address: "stripe-failing@example.test",
      password: "example secure passphrase", verified_at: Time.current)
    kept = CheckoutRequest.place!(failing, "pro", StripeCustomer.create!(user: failing, livemode: false, customer_id: "cus_test_9"))
    CheckoutAttempt.create!(user: failing, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_other",
      expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_other", { error: { type: "api_error", message: "made-up outage" } }, status: 500)

    logged = StringIO.new
    previous = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(logged)
    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:close_checkout_requests")
    error = nil
    begin
      _, err = capture_io { error = assert_raises(SystemExit) { Rake::Task["accounts:close_checkout_requests"].execute } }
    ensure
      Rails.logger = previous
    end
    assert_not error.success?
    assert_match(/could not be closed for 1 account/, err)
    assert_equal({ "cs_test_1" => "expired" }, statuses)
    assert_equal [kept.id], CheckoutRequest.pluck(:id)
    assert_match(/Stripe::\w+/, logged.string)
    assert_no_match(/example\.test|#{failing.id}/, logged.string)
  end

  # A refused key fails every owner the same way, so waiting five minutes
  # cannot help: the operator is told to check the key, and no account is
  # named.
  test "closing every Checkout request says the Stripe key was refused when every failure was a refusal of it" do
    failing = User.create!(id: "00000000-0000-4000-8000-000000000001", email_address: "refused-key@example.test",
      password: "example secure passphrase", verified_at: Time.current)
    CheckoutRequest.place!(failing, "pro", StripeCustomer.create!(user: failing, livemode: false, customer_id: "cus_test_9"))
    CheckoutAttempt.create!(user: failing, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_other",
      expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_other", { error: { type: "invalid_request_error", message: "Invalid API Key provided" } },
      status: 401)

    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:close_checkout_requests")
    error = nil
    _, err = capture_io { error = assert_raises(SystemExit) { Rake::Task["accounts:close_checkout_requests"].execute } }
    assert_not error.success?
    assert_match(/Stripe key was refused/, err)
    assert_match(/check/i, err)
    assert_no_match(/five minutes/, err)
    assert_no_match(/example\.test|#{failing.id}/, err)
  end

  test "closing every Checkout request still says to run it again when a refusal of the key is mixed with another failure" do
    refused = User.create!(id: "00000000-0000-4000-8000-000000000001", email_address: "refused-key@example.test",
      password: "example secure passphrase", verified_at: Time.current)
    CheckoutRequest.place!(refused, "pro", StripeCustomer.create!(user: refused, livemode: false, customer_id: "cus_test_9"))
    CheckoutAttempt.create!(user: refused, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_refused",
      expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_refused", { error: { type: "invalid_request_error", message: "Invalid API Key provided" } },
      status: 401)
    outage = User.create!(id: "00000000-0000-4000-8000-000000000002", email_address: "outage@example.test",
      password: "example secure passphrase", verified_at: Time.current)
    CheckoutRequest.place!(outage, "pro", StripeCustomer.create!(user: outage, livemode: false, customer_id: "cus_test_8"))
    CheckoutAttempt.create!(user: outage, livemode: false, plan: "pro", status: "complete", stripe_session_id: "cs_test_outage",
      expires_at: 1.day.from_now)
    stub_stripe(:get, "/checkout/sessions/cs_test_outage", { error: { type: "api_error", message: "made-up outage" } }, status: 500)

    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:close_checkout_requests")
    error = nil
    _, err = capture_io { error = assert_raises(SystemExit) { Rake::Task["accounts:close_checkout_requests"].execute } }
    assert_not error.success?
    assert_match(/five minutes/, err)
    assert_no_match(/Stripe key was refused/, err)
  end
end
