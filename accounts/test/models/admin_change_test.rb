require "test_helper"
require "rake"

class AdminChangeTest < ActiveSupport::TestCase
  include StripeStub

  PASSWORD = "a sufficiently long passphrase"

  setup do
    @actor = User.create!(email_address: "operator@example.test", password: PASSWORD, verified_at: Time.current)
    @actor.update!(role: "admin")
    @session = UserSession.lookup(UserSession.issue(@actor, "browser"), "browser")
    @target = User.create!(email_address: "original@example.test", password: PASSWORD, verified_at: Time.current)
  end

  test "profile saves audit each changed field without secrets and revoke credentials" do
    native = UserSession.issue(@target, "native")
    browser = UserSession.issue(@target, "browser")
    grant = WorkspaceGrant.issue(native)
    AccountMailRequest.enqueue(@target, "recover")
    verified = @target.verified_at
    AdminChange.update_profile!(@session, @target, {
      first_name: "Ada", last_name: "Lane", email_address: "New@example.test", password: "a new safe passphrase", role: "admin"
    })
    assert_equal "Ada Lane", @target.display_name
    assert_equal "AL", @target.initials
    assert_equal verified, @target.verified_at
    assert_equal "new@example.test", @target.email_address
    assert @target.authenticate("a new safe passphrase")
    assert_nil UserSession.lookup(native, "native")
    assert_nil UserSession.lookup(browser, "browser")
    assert_nil WorkspaceGrant.redeem(grant)
    assert_empty AccountMailRequest.where(user: @target)
    assert_equal %w[email_address first_name last_name password role], AdminChange.order(:field).pluck(:field)
    assert_equal [[@actor.id, @target.id]], AdminChange.distinct.pluck(:actor_id, :target_id)
    assert_equal %w[actor_id created_at field id target_id], AdminChange.column_names.sort
    assert EmailChangeNotice.deliver_next
    assert_equal ["original@example.test"], ActionMailer::Base.deliveries.last.to
    assert_empty EmailChangeNotice.all
  end

  test "a failed multi-field save preserves the account, sessions, mail and audit" do
    native = UserSession.issue(@target, "native")
    error = assert_raises(ActiveRecord::RecordInvalid) do
      AdminChange.update_profile!(@session, @target, { first_name: "Ada", email_address: @actor.email_address })
    end
    assert_includes error.record.errors[:email_address], "Another account uses this email."
    assert_equal "Ada", error.record.first_name
    assert_equal "original@example.test", @target.reload.display_name
    assert_equal "O", @target.initials
    assert UserSession.lookup(native, "native")
    assert_empty AdminChange.all
    assert_empty EmailChangeNotice.all
    assert_raises(ActiveRecord::RecordInvalid) { AdminChange.update_profile!(@session, @target, { password: "short" }) }
    assert @target.reload.authenticate(PASSWORD)
  end

  test "stripe email stays pending across failures and the next save retries the same operation" do
    StripeCustomer.create!(user: @target, customer_id: "cus_test_1", livemode: false)
    keys = []
    stub_stripe(:post, "/customers/cus_test_1", status: 400) do |request|
      keys << request.headers.fetch("Idempotency-Key")
      assert_equal "later@example.test", stripe_form(request).fetch("email")
      { error: { type: "invalid_request_error", message: "Unavailable" } }
    end
    AdminChange.update_profile!(@session, @target, { email_address: "later@example.test" })
    assert @target.reload.stripe_email_pending?
    stub_stripe(:post, "/customers/cus_test_1") do |request|
      keys << request.headers.fetch("Idempotency-Key")
      customer_object
    end
    AdminChange.update_profile!(@session, @target, { first_name: "Ada" })
    refute @target.reload.stripe_email_pending?
    assert_equal 2, keys.size
    assert_equal keys.first, keys.last
    refute_includes keys.first, "@"
  end

  test "operator tasks promote by email and retry pending Stripe email after configuration returns" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:make_admin")
    saved_email = ENV["EMAIL"]
    ENV["EMAIL"] = "UNKNOWN@example.test"
    error = assert_raises(SystemExit) { Rake::Task["accounts:make_admin"].execute }
    refute_equal 0, error.status
    assert_equal 1, User.where(role: "admin").count
    ENV["EMAIL"] = "ORIGINAL@example.test"
    Rake::Task["accounts:make_admin"].execute
    assert @target.reload.admin?
    StripeCustomer.create!(user: @target, customer_id: "cus_test_1", livemode: false)
    ENV.delete("STRIPE_WEBHOOK_SECRET")
    AdminChange.update_profile!(@session, @target, { email_address: "changed@example.test" })
    assert @target.reload.stripe_email_pending?
    ENV.update(StripeStub.environment)
    call = stub_stripe(:post, "/customers/cus_test_1", customer_object)
    Rake::Task["accounts:sync_stripe_emails"].execute
    assert_requested call
    refute @target.reload.stripe_email_pending?
  ensure
    saved_email.nil? ? ENV.delete("EMAIL") : ENV["EMAIL"] = saved_email
  end

  test "lock and deletion refuse the actor and acknowledge deletion to the former owner" do
    assert_raises(AdminChange::Forbidden) { AdminChange.lock!(@session, @actor) }
    assert_raises(AdminChange::Forbidden) { AdminChange.delete!(@session, @actor, @actor.email_address) }
    assert_raises(AdminChange::Forbidden) { AdminChange.update_profile!(@session, @actor, { role: "user" }) }
    native = UserSession.issue(@target, "native")
    grant = WorkspaceGrant.issue(native)
    AdminChange.lock!(@session, @target)
    assert_nil WorkspaceGrant.redeem(grant)
    assert_nil UserSession.sign_in(@target.email_address, PASSWORD, "browser")
    AdminChange.unlock!(@session, @target)
    assert UserSession.sign_in(@target.email_address, PASSWORD, "browser")
    assert_equal :mismatch, AdminChange.delete!(@session, @target, @target.email_address.upcase)
    assert_equal :deleted, AdminChange.delete!(@session, @target, @target.email_address)
    assert AccountDeletionNotice.deliver_next
    message = ActionMailer::Base.deliveries.last
    assert_equal ["original@example.test"], message.to
    assert_equal "Your Leverage account was deleted by the Leverage team. It can't be recovered.\n\n" \
      "If you have a question about it, write to info@ageoflever.com.", message.body.decoded.strip
    @actor.destroy!
    assert_equal %w[delete lock unlock], AdminChange.order(:field).pluck(:field)
  end

  test "plan feature fields are recorded as feature_<feature>@<plan key> and no other shape is" do
    %w[feature_agents@plus feature_hosted_apps@none feature_api_tokens@pro feature_imaginarium@a_1].each do |field|
      assert AdminChange.new(actor_id: @actor.id, field: field).valid?, "#{field} should be valid"
    end
    %w[feature_agents feature_agents@ feature_nothing@plus feature_agents@Plus feature_agents@p feature_agents@plus@none
      feature_agents@plus\n].each do |field|
      refute AdminChange.new(actor_id: @actor.id, field: field).valid?, "#{field.inspect} should be refused"
    end
    assert AdminChange.new(actor_id: @actor.id, field: "live_apps_per_account").valid?, "recorded rows stay valid"
  end
end
