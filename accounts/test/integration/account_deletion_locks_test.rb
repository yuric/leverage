require "test_helper"
require_relative "../support/admin_browser"

# Deleting an account with an open Checkout expires it in Stripe first
# (ADR 0023). No lock is held while Stripe answers: neither the admin lock
# every admin action and owner deletion takes, nor the account's row lock.
# The tests commit, so an independent connection can try both locks while
# Stripe is answering.
class AccountDeletionLocksTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  uses_transaction :test_an_owner_deletion_holds_no_lock_while_Stripe_expires_the_Checkout
  uses_transaction :test_an_admin_deletion_holds_no_lock_while_Stripe_expires_the_Checkout

  def open_checkout(user)
    StripeCustomer.create!(user: user, livemode: false, customer_id: "cus_test_1")
    stub_stripe(:get, "/subscriptions", { object: "list", url: "/v1/subscriptions", has_more: false, data: [] })
    CheckoutAttempt.create!(user: user, livemode: false, plan: "pro", stripe_session_id: "cs_test_1", expires_at: 1.day.from_now)
  end

  # From another connection: the admin lock and the account's row lock can
  # be taken at once.
  def assert_locks_free(user)
    Thread.new do
      User.connection_pool.with_connection do |db|
        User.transaction do
          db.execute("SET LOCAL lock_timeout = '1s'")
          User.with_admin_access_lock do
            assert_equal user.id, User.lock("FOR UPDATE NOWAIT").find(user.id).id
          end
        end
      end
    end.value
  end

  # The deletion lists the Customer's subscriptions, holding no lock either.
  def stub_expiry(user)
    stub_stripe(:get, "/subscriptions") do
      assert_locks_free(user)
      { object: "list", url: "/v1/subscriptions", has_more: false, data: [] }
    end
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1"))
    stub_stripe(:post, "/checkout/sessions/cs_test_1/expire") do
      assert_locks_free(user)
      checkout_object("cs_test_1", status: "expired")
    end
  end

  def clean_up(*users)
    emails = users.map(&:email_address)
    AccountDeletionNotice.where(email_address: emails).delete_all
    AdminChange.where(actor_id: users.map(&:id)).delete_all
    HostingRequest.where(account_id: users.map(&:id)).delete_all
    RequestLimit.delete_all
    User.where(id: users.map(&:id)).destroy_all
  end

  def test_an_owner_deletion_holds_no_lock_while_Stripe_expires_the_Checkout
    owner = account("subscriber@example.test")
    token = UserSession.issue(owner, "native")
    open_checkout(owner)
    expire = stub_expiry(owner)

    post "/account_deletion", params: { account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" } }, as: :json,
      headers: { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
    assert_response :no_content
    assert_requested expire, times: 1
    assert_requested :get, %r{/v1/subscriptions\?}, times: 1
    assert_not User.exists?(owner.id)
    assert_empty CheckoutAttempt.where(user_id: owner.id)
  ensure
    clean_up(*[owner].compact)
  end

  def test_an_admin_deletion_holds_no_lock_while_Stripe_expires_the_Checkout
    admin = account("operator@example.test", role: "admin")
    target = account("subscriber@example.test")
    open_checkout(target)
    expire = stub_expiry(target)
    sign_in(admin)

    admin_delete "/admin/users/#{target.id}", typed_email: target.email_address
    assert_redirected_to "/admin/users"
    assert_requested expire, times: 1
    assert_requested :get, %r{/v1/subscriptions\?}, times: 1
    assert_not User.exists?(target.id)
    assert AdminChange.exists?(actor_id: admin.id, target_id: target.id, field: "delete")
  ensure
    clean_up(*[admin, target].compact)
  end

  def delete_natively(owner, token)
    post "/account_deletion", params: { account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" } }, as: :json,
      headers: { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  test "a payment that wins the race with the expiry refuses the deletion" do
    owner = account("subscriber@example.test")
    token = UserSession.issue(owner, "native")
    open_checkout(owner)
    stub_request(:get, "#{StripeStub::API}/checkout/sessions/cs_test_1")
      .to_return(stripe_json(checkout_object("cs_test_1")))
      .then.to_return(stripe_json(checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1")))
    stub_stripe(:post, "/checkout/sessions/cs_test_1/expire",
      { error: { type: "invalid_request_error", message: "Only open sessions can be expired" } }, status: 400)
    stub_stripe(:get, "/subscriptions/sub_test_1", subscription_object(plan: "pro"))

    delete_natively(owner, token)
    assert_response :conflict
    assert_equal "subscription_running", response.parsed_body.fetch("code")
    assert User.exists?(owner.id)
    assert_equal "complete", CheckoutAttempt.sole.status
    assert_equal "active", Subscription.sole.status
  end

  test "a completion whose subscription Stripe cannot answer leaves the Checkout open and the account kept" do
    owner = account("subscriber@example.test")
    token = UserSession.issue(owner, "native")
    open_checkout(owner)
    stub_stripe(:get, "/checkout/sessions/cs_test_1", checkout_object("cs_test_1", status: "complete", subscription: "sub_test_1"))
    stub_stripe(:get, "/subscriptions/sub_test_1", { error: { type: "api_error", message: "made-up outage" } }, status: 500)

    delete_natively(owner, token)
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert User.exists?(owner.id)
    assert_equal "open", CheckoutAttempt.sole.status
    assert_empty Subscription.all
  end

  # Another request opens a Checkout for another plan while Stripe expires
  # this one: as Checkout.open does, it closes the open attempt first.
  def reopen_while_expiring(owner, request, session_id)
    CheckoutAttempt.where(stripe_session_id: request.uri.path.split("/")[-2]).update_all(status: "expired")
    CheckoutAttempt.create!(user: owner, livemode: false, plan: "plus", stripe_session_id: session_id, expires_at: 1.day.from_now)
  end

  test "a Checkout opened while the first is expired is expired too, and one that keeps reopening refuses" do
    owner = account("subscriber@example.test")
    token = UserSession.issue(owner, "native")
    open_checkout(owner)
    reopen = 1
    stub_request(:get, %r{\A#{Regexp.escape(StripeStub::API)}/checkout/sessions/cs_test_\d+\z})
      .to_return { |request| stripe_json(checkout_object(request.uri.path.split("/").last)) }
    stub_request(:post, %r{\A#{Regexp.escape(StripeStub::API)}/checkout/sessions/cs_test_\d+/expire\z}).to_return do |request|
      if reopen.positive?
        reopen -= 1
        reopen_while_expiring(owner, request, "cs_test_2")
      end
      stripe_json(checkout_object(request.uri.path.split("/")[-2], status: "expired"))
    end

    delete_natively(owner, token)
    assert_response :no_content
    assert_not User.exists?(owner.id)
    assert_requested :post, "#{StripeStub::API}/checkout/sessions/cs_test_2/expire", times: 1

    owner = account("subscriber@example.test")
    token = UserSession.issue(owner, "native")
    open_checkout(owner)
    reopened = 1
    stub_request(:post, %r{\A#{Regexp.escape(StripeStub::API)}/checkout/sessions/cs_test_\d+/expire\z}).to_return do |request|
      reopened += 1
      reopen_while_expiring(owner, request, "cs_test_#{reopened}")
      stripe_json(checkout_object(request.uri.path.split("/")[-2], status: "expired"))
    end
    delete_natively(owner, token)
    assert_response :service_unavailable
    assert_equal "billing_unavailable", response.parsed_body.fetch("code")
    assert User.exists?(owner.id)
    assert_equal User::CHECKOUT_CLOSES, CheckoutAttempt.where(user: owner, status: "expired").count
  end
end
