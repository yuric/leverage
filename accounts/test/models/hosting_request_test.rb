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

  def state_path = "/admin/v1/accounts/#{@owner.id}/state"
  def teardown_path = "/admin/v1/accounts/#{@owner.id}/teardown"

  test "Lock and Unlock write versioned state requests in their own transactions" do
    AdminChange.lock!(@admin_session, @owner)
    lock = HostingRequest.sole
    assert_equal [@owner.id, "state", "disabled"], [lock.account_id, lock.kind, lock.state]
    stub_admin(:put, state_path, { account_id: @owner.id, state: "disabled", version: lock.version })
    assert HostingRequest.deliver_next
    AdminChange.unlock!(@admin_session, @owner)
    unlock = HostingRequest.sole
    assert_equal "active", unlock.state
    assert_operator unlock.version, :>, lock.version
    assert_equal unlock.version, @owner.reload.hosting_state_version
  end

  # FR-098: the hosting service turns Share off only on an applied
  # disabled, so an Unlock never replaces a Lock it has not yet confirmed.
  test "an Unlock keeps an undelivered Lock, which reaches the hosting service first" do
    AdminChange.lock!(@admin_session, @owner)
    lock_version = HostingRequest.sole.version
    AdminChange.unlock!(@admin_session, @owner)
    waiting = HostingRequest.sole
    assert_equal ["disabled", lock_version], [waiting.state, waiting.version]
    unlock_version = @owner.reload.hosting_state_version
    assert_operator unlock_version, :>, lock_version

    sent = []
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_return do |request|
      body = JSON.parse(request.body)
      sent << body
      admin_json({ account_id: @owner.id, state: body["state"], version: body["version"] })
    end
    assert HostingRequest.deliver_next
    follow = HostingRequest.sole
    assert_equal ["active", unlock_version, 0], [follow.state, follow.version, follow.attempts]
    assert HostingRequest.deliver_next
    assert_empty HostingRequest.all
    assert_equal [{ "state" => "disabled", "version" => lock_version }, { "state" => "active", "version" => unlock_version }], sent
  end

  test "an Unlock after a Lock that is still being retried still waits for it" do
    AdminChange.lock!(@admin_session, @owner)
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_return(status: 503)
    assert HostingRequest.deliver_next
    AdminChange.unlock!(@admin_session, @owner)
    assert_equal ["disabled", 1], [HostingRequest.sole.state, HostingRequest.sole.attempts]
  end

  test "Lock, Unlock and Lock again before delivery send one disabled, the newest" do
    AdminChange.lock!(@admin_session, @owner)
    AdminChange.unlock!(@admin_session, @owner)
    AdminChange.lock!(@admin_session, @owner)
    newest = @owner.reload.hosting_state_version
    assert_equal ["disabled", newest], [HostingRequest.sole.state, HostingRequest.sole.version]
    stub_admin(:put, state_path, { account_id: @owner.id, state: "disabled", version: newest })
    assert HostingRequest.deliver_next
    assert_empty HostingRequest.all
    assert_admin_called(:put, state_path) { |request| JSON.parse(request.body) == { "state" => "disabled", "version" => newest } }
  end

  test "a confirmed Lock of an account still locked queues nothing more" do
    AdminChange.lock!(@admin_session, @owner)
    version = HostingRequest.sole.version
    stub_admin(:put, state_path, { account_id: @owner.id, state: "disabled", version: version })
    assert HostingRequest.deliver_next
    assert_empty HostingRequest.all
  end

  def backlog
    io = StringIO.new
    HostingRequest.report_backlog(io)
    JSON.parse(io.string)
  end

  # The alarm in infra/accounts/service.yaml reads this line through a
  # metric filter on the worker's log. The wait is the oldest request's
  # real age, from when it was first written.
  test "the backlog report gives the oldest request's wait" do
    io = StringIO.new
    HostingRequest.report_backlog(io)
    assert_equal({ "metric" => "hosting_request_oldest_seconds", "value" => 0, "pending" => 0 }, JSON.parse(io.string))

    freeze_time
    AdminChange.lock!(@admin_session, @owner)
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_return(status: 503)
    assert HostingRequest.deliver_next # retried in 1 s
    travel 1.second
    assert HostingRequest.deliver_next # in 2 s
    travel 2.seconds
    assert HostingRequest.deliver_next # in 4 s
    travel 30.seconds
    io = StringIO.new
    HostingRequest.report_backlog(io)
    assert_equal({ "metric" => "hosting_request_oldest_seconds", "value" => 33, "pending" => 1 }, JSON.parse(io.string))
  end

  test "a fresh request reports no wait" do
    AdminChange.lock!(@admin_session, @owner)
    assert_equal({ "metric" => "hosting_request_oldest_seconds", "value" => 0, "pending" => 1 }, backlog)
  end

  # A retry the worker takes late, or not at all, still counts from when
  # the request was written, not from its retry schedule.
  test "the backlog counts real age through late retries" do
    freeze_time
    AdminChange.lock!(@admin_session, @owner)
    created_at = HostingRequest.sole.created_at
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_return(status: 503)
    assert HostingRequest.deliver_next
    travel 40.seconds
    assert HostingRequest.deliver_next
    travel 20.seconds
    assert_equal 60, backlog["value"]
    assert_equal created_at, HostingRequest.sole.created_at
  end

  # A newer state replaces an undelivered one, but the account has waited
  # since the first: the age is kept, and so through a confirmed Lock's
  # queued Unlock.
  test "a newer state that replaces an undelivered one keeps its age" do
    freeze_time
    AdminChange.lock!(@admin_session, @owner)
    travel 10.seconds
    AdminChange.unlock!(@admin_session, @owner)
    travel 10.seconds
    AdminChange.lock!(@admin_session, @owner)
    travel 5.seconds
    assert_equal({ "metric" => "hosting_request_oldest_seconds", "value" => 25, "pending" => 1 }, backlog)

    AdminChange.unlock!(@admin_session, @owner)
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_return do |request|
      body = JSON.parse(request.body)
      admin_json({ account_id: @owner.id, state: body["state"], version: body["version"] })
    end
    assert HostingRequest.deliver_next
    assert_equal "active", HostingRequest.sole.state
    travel 5.seconds
    assert_equal 30, backlog["value"]
  end

  test "the oldest of several requests sets the wait" do
    freeze_time
    other = account("second@example.test")
    AdminChange.lock!(@admin_session, @owner)
    travel 7.seconds
    AdminChange.lock!(@admin_session, other)
    travel 3.seconds
    assert_equal({ "metric" => "hosting_request_oldest_seconds", "value" => 10, "pending" => 2 }, backlog)
    AdminChange.delete!(@admin_session, other, other.email_address)
    assert_equal({ "metric" => "hosting_request_oldest_seconds", "value" => 10, "pending" => 2 }, backlog)
    HostingRequest.where(account_id: @owner.id).delete_all
    assert_equal 0, backlog["value"]
  end

  test "a Lock refused by its guard writes no request" do
    assert_raises(AdminChange::Forbidden) { AdminChange.lock!(@admin_session, @admin) }
    assert_empty HostingRequest.all
  end

  test "the worker delivers the newest state, signed for the admin function URL, and retries until 200" do
    AdminChange.lock!(@admin_session, @owner)
    version = HostingRequest.sole.version
    stub_request(:put, "#{HostingStub::ADMIN_URL}#{state_path}").to_return(status: 503).then
      .to_return(admin_json({ account_id: @owner.id, state: "disabled", version: version }))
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
    stub_admin(:put, state_path, { account_id: @owner.id, state: "tearing_down", version: 1 })
    assert HostingRequest.deliver_next
    assert_empty HostingRequest.all
  end

  test "deleting an account writes its teardown request in the same transaction" do
    AdminChange.lock!(@admin_session, @owner)
    account_id = @owner.id
    assert_equal :deleted, AdminChange.delete!(@admin_session, @owner, @owner.email_address)
    teardown = HostingRequest.sole
    assert_equal [account_id, "teardown", nil, nil], [teardown.account_id, teardown.kind, teardown.state, teardown.version]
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
    account_id = @owner.id
    AdminChange.delete!(@admin_session, @owner, @owner.email_address)
    stub_request(:post, "#{HostingStub::ADMIN_URL}/admin/v1/accounts/#{account_id}/teardown").to_return(status: 500).then
      .to_return(admin_json({ account_id: account_id, state: "tearing_down", apps_left: 1 }, status: 202))
    assert HostingRequest.deliver_next
    assert_equal 1, HostingRequest.sole.attempts
    travel 2.seconds do
      assert HostingRequest.deliver_next
    end
    assert_empty HostingRequest.all
    assert_requested(:post, "#{HostingStub::ADMIN_URL}/admin/v1/accounts/#{account_id}/teardown", times: 2) do |request|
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
