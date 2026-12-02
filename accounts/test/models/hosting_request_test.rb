require "test_helper"
require_relative "../support/admin_browser"
require_relative "../support/hosting_stub"

# Lock, Unlock and account deletion reach the hosting service through the
# worker, which retries until the hosting service confirms (FR-184, FR-185;
# hosting-api.md, "Set an account's state" and "Tear an account down").
class HostingRequestTest < ActiveSupport::TestCase
  include AdminBrowser
  include HostingStub
  include StripeStub

  setup do
    @admin = account("operator@example.test", role: "admin")
    @owner = account("owner@example.test")
    @admin_session = UserSession.create!(user: @admin, kind: "browser", token_digest: SecureRandom.hex(32),
      expires_at: 1.day.from_now)
  end

  def state_path = "/admin/v1/accounts/#{@owner.numeric_id}/state"
  def teardown_path = "/admin/v1/accounts/#{@owner.numeric_id}/teardown"

  test "Lock and Unlock write versioned state requests in their own transactions" do
    AdminChange.lock!(@admin_session, @owner)
    lock = HostingRequest.sole
    assert_equal [@owner.numeric_id, "state", "disabled"], [lock.account_id, lock.kind, lock.state]
    AdminChange.unlock!(@admin_session, @owner)
    unlock = HostingRequest.sole
    assert_equal "active", unlock.state
    assert_operator unlock.version, :>, lock.version
    assert_equal unlock.version, @owner.reload.hosting_state_version
  end

  test "a Lock refused by its guard writes no request" do
    assert_raises(AdminChange::Forbidden) { AdminChange.lock!(@admin_session, @admin) }
    assert_empty HostingRequest.all
  end

  test "the worker delivers the newest state, signed for the admin function URL, and retries until 200" do
    AdminChange.lock!(@admin_session, @owner)
    version = HostingRequest.sole.version
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_return(status: 503).then
      .to_return(admin_json({ account_id: @owner.numeric_id.to_s, state: "disabled", version: version }))
    assert HostingRequest.deliver_next
    assert_equal 1, HostingRequest.sole.attempts
    refute HostingRequest.deliver_next
    travel 2.seconds do
      assert HostingRequest.deliver_next
      assert_empty HostingRequest.all
    end
    assert_requested(:put, "#{HostingStub::ADMIN_URL}#{state_path}", times: 2) do |request|
      signed_for_lambda?(request) && JSON.parse(request.body) == { "state" => "disabled", "version" => version } &&
        request.headers["X-Amz-Content-Sha256"] == OpenSSL::Digest::SHA256.hexdigest(request.body)
    end
  end

  test "a network failure or an unexpected answer is retried, never dropped" do
    AdminChange.lock!(@admin_session, @owner)
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_timeout.then
      .to_return(admin_json({ error: { code: "forbidden", message: "Wrong role" } }, status: 403))
    assert HostingRequest.deliver_next
    travel 2.seconds do
      assert HostingRequest.deliver_next
    end
    assert_equal 2, HostingRequest.sole.attempts
  end

  test "an account torn down takes a late state as delivered" do
    AdminChange.lock!(@admin_session, @owner)
    stub_admin(:put, state_path, { account_id: @owner.numeric_id.to_s, state: "tearing_down", version: 1 })
    assert HostingRequest.deliver_next
    assert_empty HostingRequest.all
  end

  test "deleting an account writes its teardown request in the same transaction" do
    AdminChange.lock!(@admin_session, @owner)
    numeric_id = @owner.numeric_id
    assert_equal :deleted, AdminChange.delete!(@admin_session, @owner, @owner.email_address)
    teardown = HostingRequest.sole
    assert_equal [numeric_id, "teardown", nil, nil], [teardown.account_id, teardown.kind, teardown.state, teardown.version]
  end

  test "a deletion that does not happen writes no teardown request" do
    assert_equal :mismatch, AdminChange.delete!(@admin_session, @owner, "someone-else@example.test")
    assert_empty HostingRequest.all
    Subscription.create!(user: @owner, livemode: false, stripe_subscription_id: "sub_test_running", stripe_created_at: Time.current,
      plan: "starter", status: "active", current_period_end: 1.month.from_now)
    assert_equal :subscription_running, AdminChange.delete!(@admin_session, @owner, @owner.email_address)
    assert_empty HostingRequest.all
  end

  test "an owner's own deletion writes the teardown request too" do
    user_session = UserSession.create!(user: @owner, kind: "native", token_digest: SecureRandom.hex(32), expires_at: 1.day.from_now)
    assert_equal :deleted, User.delete_with_password(user_session, AdminBrowser::PASSWORD)
    assert_equal "teardown", HostingRequest.sole.kind
  end

  test "the worker delivers a teardown until the hosting service accepts it" do
    numeric_id = @owner.numeric_id
    AdminChange.delete!(@admin_session, @owner, @owner.email_address)
    stub_request(:post, "#{HostingStub::ADMIN_URL}/admin/v1/accounts/#{numeric_id}/teardown").to_return(status: 500).then
      .to_return(admin_json({ account_id: numeric_id.to_s, state: "tearing_down", apps_left: 1 }, status: 202))
    assert HostingRequest.deliver_next
    assert_equal 1, HostingRequest.sole.attempts
    travel 2.seconds do
      assert HostingRequest.deliver_next
    end
    assert_empty HostingRequest.all
    assert_requested(:post, "#{HostingStub::ADMIN_URL}/admin/v1/accounts/#{numeric_id}/teardown", times: 2) do |request|
      signed_for_lambda?(request) && request.body == "{}"
    end
  end

  test "without the hosting service configured, requests wait" do
    ENV.delete("HOSTING_ADMIN_URL")
    AdminChange.lock!(@admin_session, @owner)
    refute HostingRequest.deliver_next
    assert_equal 0, HostingRequest.sole.attempts
  end
end
