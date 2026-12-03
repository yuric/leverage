require "test_helper"

# The Checkout attempt id (FR-010, FR-011): Checkout answers the public id
# of the attempt it opened or reopened, an unguessable token that is also
# the Checkout request's id in the Stripe session's metadata, never the
# row's id; the status read takes it, and Cancel of
# one attempt is a route of its own, DELETE /subscription/checkout/:attempt,
# so a waiting sheet reads and ends only its own Checkout, and a server
# without the route answers 404 instead of ending another. The unscoped
# DELETE stays for released Mac builds.
class CheckoutAttemptScopeTest < ActionDispatch::IntegrationTest
  include StripeStub

  setup do
    @user = User.create!(email_address: "scoped@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
  end

  def auth(token = @token)
    { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def choose(plan)
    post "/subscription/checkout", params: JSON.generate(plan: plan), headers: auth.merge("Content-Type" => "application/json")
    assert_response :created
    response.parsed_body.fetch("checkout")
  end

  def read(attempt, token: @token)
    get "/subscription/checkout", params: { attempt: attempt }, headers: auth(token)
    assert_response :ok
    response.parsed_body.fetch("checkout")
  end

  # The scoped Cancel's answer: the attempt as it now is, or nil on 404.
  def cancel(attempt, token: @token)
    delete "/subscription/checkout/#{attempt}", headers: auth(token)
    return assert_response(:not_found) && nil if response.status == 404

    assert_response :ok
    response.parsed_body.fetch("checkout")
  end

  def attempt(user: @user, plan: "plus", status: "open", expires_at: 1.hour.from_now.change(usec: 0), session: "cs_test_#{SecureRandom.hex(4)}",
    public_id: SecureRandom.uuid, **rest)
    CheckoutAttempt.create!(user: user, livemode: false, plan: plan, status: status, stripe_session_id: session, expires_at: expires_at,
      public_id: public_id, **rest)
  end

  def rows = CheckoutAttempt.order(:id).pluck(:id, :status)

  test "Checkout answers the id of the attempt it opened, the same id when it reopens it and a new one for another plan" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions

    first = choose("plus")
    plus = CheckoutAttempt.sole
    assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, first.fetch("id"))
    assert_equal plus.public_id, first.fetch("id")
    assert_not_equal plus.id.to_s, first.fetch("id")
    assert_equal first.fetch("id"), stripe_sessions.created.fetch("cs_test_1").dig(:metadata, "leverage_checkout_request"),
      "the id is the one the Stripe session carries"

    assert_equal first.fetch("id"), choose("plus").fetch("id")

    other = choose("pro")
    assert_equal CheckoutAttempt.find_by!(plan: "pro").public_id, other.fetch("id")
    assert_not_equal first.fetch("id"), other.fetch("id")
  end

  test "the status read by id answers that attempt, also when another attempt shares its plan and expiry" do
    at = 1.hour.from_now.change(usec: 0)
    older = attempt(status: "expired", expires_at: at)
    newer = attempt(status: "open", expires_at: at)

    assert_equal({ "id" => older.public_id, "plan" => "plus", "expires_at" => at.utc.iso8601, "status" => "expired" }, read(older.public_id))
    assert_equal "open", read(newer.public_id).fetch("status")
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "an attempt a newer Checkout replaced reads expired by its id, and the newer one stays open and untouched" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    first = choose("plus")
    second = choose("pro")
    before = rows

    assert_equal "expired", read(first.fetch("id")).fetch("status")
    assert_equal "open", read(second.fetch("id")).fetch("status")
    assert_equal before, rows
  end

  test "past its expiry by the service's clock, an attempt still open in the row is read from Stripe by its id, writing nothing" do
    late = attempt(expires_at: 1.minute.ago.change(usec: 0), session: "cs_test_late")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    session = checkout_object("cs_test_late", status: "expired").merge(metadata: { leverage_checkout_request: late.public_id })
    retrieve = stub_stripe(:get, "/checkout/sessions/cs_test_late", session)
    before = rows

    assert_equal "expired", read(late.public_id).fetch("status")
    assert_requested retrieve, times: 1
    assert_not_requested :post, /api\.stripe\.com/
    assert_equal before, rows
  end

  test "an id of another account's attempt, an unknown id or one that is not a number is answered as none" do
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    theirs = attempt(user: other)

    [theirs.public_id, theirs.id.to_s, SecureRandom.uuid, "not-a-number", ""].each do |id|
      assert_nil read(id), id.inspect
    end
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "Cancel with the id of the open attempt expires it" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    opened = choose("plus")

    answer = cancel(opened.fetch("id"))

    assert_equal({ "id" => opened.fetch("id"), "plan" => "plus", "expires_at" => opened.fetch("expires_at"), "status" => "expired" }, answer)
    assert_equal "expired", CheckoutAttempt.sole.status
    assert_equal "expired", stripe_sessions.created.fetch("cs_test_1").fetch(:status)
    assert_equal "expired", cancel(opened.fetch("id")).fetch("status"), "a second Cancel confirms the expiry again"
  end

  test "Cancel of an attempt paid before it could expire answers complete, and the payment is kept" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    opened = choose("plus")
    stripe_sessions.complete("cs_test_1", subscription: "sub_test_1")
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object)

    assert_equal "complete", cancel(opened.fetch("id")).fetch("status")
    assert_equal "complete", CheckoutAttempt.sole.status
    assert_equal "plus", Subscription.for(@user).plan
    assert_not_requested :post, %r{/checkout/sessions/cs_test_1/expire}
  end

  test "Cancel with the id of an attempt a newer Checkout replaced leaves the newer one open, here and at Stripe" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    first = choose("plus")
    choose("pro")
    before = rows
    WebMock::RequestRegistry.instance.reset!

    assert_equal "expired", cancel(first.fetch("id")).fetch("status")

    assert_equal before, rows
    assert_equal %w[expired open], stripe_sessions.created.values.pluck(:status)
    assert_not_requested :post, %r{/checkout/sessions/cs_test_2/expire}
  end

  test "Cancel with an id leaves alone a Checkout another call has asked Stripe for and not yet recorded" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    first = choose("plus")
    stripe_sessions.before_arrival = -> { raise Net::OpenTimeout }
    post "/subscription/checkout", params: JSON.generate(plan: "pro"), headers: auth.merge("Content-Type" => "application/json")
    stripe_sessions.before_arrival = nil
    request = CheckoutRequest.sole
    sent = stripe_sessions.sent.size

    assert_equal "expired", cancel(first.fetch("id")).fetch("status")

    assert_equal request, CheckoutRequest.sole
    assert_equal sent, stripe_sessions.sent.size
  end

  test "Cancel of another account's attempt, or an unknown one, answers 404 and ends nothing" do
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    theirs = attempt(user: other, session: "cs_test_theirs")
    mine = attempt(plan: "pro", session: "cs_test_mine")
    before = rows

    [theirs.public_id, mine.id.to_s, SecureRandom.uuid, "not-a-number"].each do |id|
      assert_nil cancel(id), id.inspect
      assert_equal({ "error" => "There is no such Checkout." }, response.parsed_body)
    end

    assert_equal before, rows
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "the unscoped Cancel ignores an attempt in its query, as it did before the scoped route" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    first = choose("plus")
    choose("pro")

    delete "/subscription/checkout", params: { attempt: first.fetch("id") }, headers: auth
    assert_response :no_content

    assert_equal %w[expired expired], CheckoutAttempt.order(:id).pluck(:status)
  end

  test "a row with no expiry is read by its id: a closed one from the row, an open one from Stripe" do
    closed = attempt(status: "expired", expires_at: nil)
    open = attempt(status: "open", expires_at: nil, session: "cs_test_noexpiry")
    StripeCustomer.create!(user: @user, livemode: false, customer_id: "cus_test_1")
    session = checkout_object("cs_test_noexpiry").merge(metadata: { leverage_checkout_request: open.public_id })
    retrieve = stub_stripe(:get, "/checkout/sessions/cs_test_noexpiry", session)

    assert_equal({ "id" => closed.public_id, "plan" => "plus", "expires_at" => nil, "status" => "expired" }, read(closed.public_id))
    assert_equal "open", read(open.public_id).fetch("status")
    assert_requested retrieve, times: 1
  end

  test "Cancel without an id still expires the owner's open Checkout, as older Mac builds expect" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    choose("plus")
    choose("pro")

    delete "/subscription/checkout", headers: auth
    assert_response :no_content

    assert_equal %w[expired expired], CheckoutAttempt.order(:id).pluck(:status)
  end

  test "after a restore reissues a row id, a Cancel by the earlier attempt's id answers 404 and leaves the new Checkout open" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    held = choose("plus")
    row = CheckoutAttempt.sole
    # The restore loses the row; the owner's next Checkout gets the same row id.
    CheckoutAttempt.delete_all
    StripeCustomer.delete_all
    newer = choose("pro")
    CheckoutAttempt.sole.update_columns(id: row.id)
    stripe_sessions.created.fetch("cs_test_1")[:status] = "expired"

    assert_nil cancel(held.fetch("id"))
    assert_equal "open", CheckoutAttempt.sole.status
    assert_equal "open", stripe_sessions.created.fetch("cs_test_2").fetch(:status)
    assert_not_requested :post, %r{/checkout/sessions/cs_test_2/expire}
    assert_equal "open", read(newer.fetch("id")).fetch("status")
  end

  test "Cancel expires nothing when the Stripe session does not carry the attempt's id" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    choose("plus")
    row = CheckoutAttempt.sole
    forged = SecureRandom.uuid
    row.update_columns(public_id: forged)

    assert_nil cancel(forged)
    assert_equal "open", row.reload.status
    assert_equal "open", stripe_sessions.created.fetch("cs_test_1").fetch(:status)
  end

  test "a detached paid session neither confirms a poll nor records a signup through scoped Cancel" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    opened = choose("plus")
    row = CheckoutAttempt.sole
    row.update!(expires_at: 1.minute.ago)
    stripe_sessions.complete("cs_test_1", subscription: "sub_test_1")
    stripe_sessions.created.fetch("cs_test_1").fetch(:metadata)["leverage_checkout_request"] = SecureRandom.uuid

    assert_nil read(opened.fetch("id"))
    assert_nil cancel(opened.fetch("id"))
    assert_equal "open", row.reload.status
    assert_nil Subscription.for(@user)
    assert_empty BillingActivity.where(user: @user)
    assert_not_requested :get, "#{StripeStub::API}/subscriptions/sub_test_1"
  end

  test "scoped Cancel confirms payment before the subscription ID arrives and preserves the purchase barrier" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    opened = choose("plus")
    stripe_sessions.complete("cs_test_1", subscription: nil)

    assert_equal "complete", cancel(opened.fetch("id")).fetch("status")
    assert_equal "open", CheckoutAttempt.sole.status
    assert_equal :subscribed, Billing::Checkout.open(@user, "pro")
    assert_nil Subscription.for(@user)
    assert_not_requested :post, %r{/checkout/sessions/cs_test_1/expire}
    assert_equal ["cs_test_1"], stripe_sessions.created.keys
  end

  test "an open row the previous release wrote without an id gets the id its Stripe session carries when Checkout reopens it" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    choose("plus")
    row = CheckoutAttempt.sole
    carried = row.public_id
    row.update_columns(public_id: nil)

    assert_equal carried, choose("plus").fetch("id")
    assert_equal carried, row.reload.public_id
  end
end
