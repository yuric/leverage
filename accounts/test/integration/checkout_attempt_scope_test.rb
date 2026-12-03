require "test_helper"

# The Checkout attempt id (FR-010, FR-011): Checkout answers the id of the
# attempt it opened or reopened, and the status read and Cancel take it,
# so a waiting sheet reads and ends only its own Checkout. A call without
# the id keeps the earlier behaviour, for Mac builds that send none.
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

  def cancel(attempt, token: @token)
    delete "/subscription/checkout", params: { attempt: attempt }, headers: auth(token)
    assert_response :no_content
  end

  def attempt(user: @user, plan: "plus", status: "open", expires_at: 1.hour.from_now.change(usec: 0), session: "cs_test_#{SecureRandom.hex(4)}")
    CheckoutAttempt.create!(user: user, livemode: false, plan: plan, status: status, stripe_session_id: session, expires_at: expires_at)
  end

  def rows = CheckoutAttempt.order(:id).pluck(:id, :status)

  test "Checkout answers the id of the attempt it opened, the same id when it reopens it and a new one for another plan" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions

    first = choose("plus")
    plus = CheckoutAttempt.sole
    assert_equal plus.id.to_s, first.fetch("id")

    assert_equal first.fetch("id"), choose("plus").fetch("id")

    other = choose("pro")
    assert_equal CheckoutAttempt.find_by!(plan: "pro").id.to_s, other.fetch("id")
    assert_not_equal first.fetch("id"), other.fetch("id")
  end

  test "the status read by id answers that attempt, also when another attempt shares its plan and expiry" do
    at = 1.hour.from_now.change(usec: 0)
    older = attempt(status: "expired", expires_at: at)
    newer = attempt(status: "open", expires_at: at)

    assert_equal({ "id" => older.id.to_s, "plan" => "plus", "expires_at" => at.utc.iso8601, "status" => "expired" }, read(older.id))
    assert_equal "open", read(newer.id).fetch("status")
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
    retrieve = stub_stripe(:get, "/checkout/sessions/cs_test_late", checkout_object("cs_test_late", status: "expired"))
    before = rows

    assert_equal "expired", read(late.id).fetch("status")
    assert_requested retrieve, times: 1
    assert_not_requested :post, /api\.stripe\.com/
    assert_equal before, rows
  end

  test "an id of another account's attempt, an unknown id or one that is not a number is answered as none" do
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    theirs = attempt(user: other)

    [theirs.id, theirs.id + 1000, "not-a-number", ""].each do |id|
      assert_nil read(id), id.inspect
    end
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "Cancel with the id of the open attempt expires it" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    opened = choose("plus")

    cancel(opened.fetch("id"))

    assert_equal "expired", CheckoutAttempt.sole.status
    assert_equal "expired", stripe_sessions.created.fetch("cs_test_1").fetch(:status)
  end

  test "Cancel with the id of an attempt a newer Checkout replaced leaves the newer one open, here and at Stripe" do
    stub_stripe(:post, "/customers", customer_object)
    stripe_sessions
    first = choose("plus")
    choose("pro")
    before = rows
    WebMock::RequestRegistry.instance.reset!

    cancel(first.fetch("id"))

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

    cancel(first.fetch("id"))

    assert_equal request, CheckoutRequest.sole
    assert_equal sent, stripe_sessions.sent.size
  end

  test "Cancel with an id of another account's attempt, or an unknown one, ends nothing" do
    other = User.create!(email_address: "other@example.test", password: "example secure passphrase", verified_at: Time.current)
    theirs = attempt(user: other, session: "cs_test_theirs")
    mine = attempt(plan: "pro", session: "cs_test_mine")
    before = rows

    [theirs.id, mine.id + 1000, "not-a-number", ""].each { |id| cancel(id) }

    assert_equal before, rows
    assert_not_requested :any, /api\.stripe\.com/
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
end
