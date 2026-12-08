require "test_helper"

class AccountDeletionTest < ActionDispatch::IntegrationTest
  EMAIL = "leaving@example.test"
  PASSWORD = "a long example passphrase"

  setup do
    @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
  end

  def bearer(token)
    { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def delete_natively(token, password: PASSWORD, confirmation: "delete")
    input = { password: password, confirmation: confirmation }.compact
    post "/account_deletion", params: { account_deletion: input }, as: :json, headers: bearer(token)
  end

  class OfflineSmtp
    def initialize(_settings)
    end

    def deliver!(_message)
      raise IOError, "test transport is offline"
    end
  end

  # Production logs at info, as config/environments/production.rb sets.
  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io, level: :info)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  test "a native deletion needs the session, the password and a confirmation, then ends every credential" do
    native = UserSession.issue(@user, "native")
    other_mac = UserSession.issue(@user, "native")
    browser = UserSession.issue(@user, "browser")
    post "/workspace_grants", headers: { "Authorization" => "Bearer #{native}" }
    grant = response.parsed_body.fetch("grant")
    original_id = @user.id

    post "/account_deletion", params: { account_deletion: { password: PASSWORD, confirmation: "delete" } }, as: :json
    assert_response :unauthorized
    assert_equal "Sign in to Leverage again.", response.parsed_body.fetch("error")
    delete_natively(browser)
    assert_response :unauthorized
    delete_natively(native, password: "not the password")
    assert_response :forbidden
    assert_equal "Check your password.", response.parsed_body.fetch("error")
    delete_natively(native, confirmation: nil)
    assert_response :unprocessable_entity
    delete_natively(native, confirmation: "yes")
    assert_response :unprocessable_entity
    assert User.exists?(original_id)
    assert_equal 3, UserSession.count
    assert_empty AccountDeletionNotice.all

    log = capture_log do
      delete_natively(native)
      assert_response :no_content
    end
    assert_nil response.get_header("Set-Cookie")
    refute_includes log, EMAIL
    refute_includes log, PASSWORD
    refute_includes log, native
    # The one record of the deletion that outlives a database restore.
    assert_includes log, "ACCOUNT_DELETED id=#{original_id} at="
    assert_includes log, "Account deleted"

    assert_empty User.all
    assert_empty UserSession.all
    assert_empty WorkspaceGrant.all
    assert_empty AccountMailRequest.all
    [native, other_mac].each do |token|
      get "/session", headers: bearer(token)
      assert_response :unauthorized
      post "/workspace_grants", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :unauthorized
    end
    post "/workspace_grants/redeem", headers: { "Authorization" => "Bearer #{grant}" }
    assert_response :unauthorized
    delete_natively(native)
    assert_response :unauthorized
    post "/session", params: { session: { email_address: EMAIL, password: PASSWORD } }, as: :json
    assert_response :unauthorized
  end

  test "the confirmation reaches the deleted address once and the address can sign up as a new account" do
    native = UserSession.issue(@user, "native")
    original_id = @user.id
    delete_natively(native)
    assert_response :no_content
    assert_equal [EMAIL], AccountDeletionNotice.pluck(:email_address)

    assert AccountDeletionNotice.deliver_next
    mail = ActionMailer::Base.deliveries.sole
    assert_equal [EMAIL], mail.to
    assert_equal "Your Leverage account is deleted", mail.subject
    assert_match(/workspace stays locked/, mail.body.decoded)
    assert_match(/write to info@ageoflever\.com/, mail.body.decoded)
    assert_empty AccountDeletionNotice.all
    refute AccountDeletionNotice.deliver_next

    post "/registration", params: { registration: { email_address: EMAIL, password: PASSWORD } }, as: :json
    assert_response :accepted
    url = next_mail_link
    token = Rack::Utils.parse_query(url.query).fetch("token")
    post "/verification", params: { verification: { token: token, password: PASSWORD } }, as: :json
    assert_response :success
    post "/session", params: { session: { email_address: EMAIL, password: PASSWORD } }, as: :json
    assert_response :created
    refute_equal original_id, response.parsed_body.dig("user", "id")
  end

  test "links mailed before deletion stop working, including for a new account with the same address" do
    AccountMailRequest.enqueue(@user, "recover")
    recovery = Rack::Utils.parse_query(next_mail_link.query).fetch("token")
    native = UserSession.issue(@user, "native")
    delete_natively(native)
    assert_response :no_content
    User.create!(email_address: EMAIL, password: "another long passphrase", verified_at: Time.current)
    post "/password_reset/complete", params: { password_reset: { token: recovery, password: "a takeover passphrase" } }, as: :json
    assert_response :unprocessable_entity
  end

  test "the signed-in account page deletes the account behind CSRF protection and signs the browser out" do
    native = UserSession.issue(@user, "native")
    get "/account_deletion/new"
    assert_redirected_to "/session/new"
    submit_form "/session/new", "/session", session: { email_address: EMAIL, password: PASSWORD }
    get "/account"
    assert_select "a[href=?]", "/account_deletion/new", text: "Delete account"
    get "/account_deletion/new"
    assert_select "body", /locks it on that Mac/
    assert_select "body", /export your workspace/

    post "/account_deletion", params: { account_deletion: { password: PASSWORD, confirmation: "delete" } }
    assert_response :unprocessable_entity
    assert User.exists?(@user.id)
    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD }
    assert_response :unprocessable_entity
    assert User.exists?(@user.id)

    submit_form "/account_deletion/new", "/account_deletion", account_deletion: { password: PASSWORD, confirmation: "delete" }
    assert_redirected_to "/session/new"
    follow_redirect!
    assert_select "[role=status]", /account is deleted/
    get "/account"
    assert_redirected_to "/session/new"
    get "/session", headers: bearer(native)
    assert_response :unauthorized
    assert_empty User.all
  end

  test "wrong deletion passwords use the client's sign-in failure allowance" do
    native = UserSession.issue(@user, "native")
    10.times do
      delete_natively(native, password: "not the password")
      assert_response :forbidden
    end
    delete_natively(native)
    assert_response :too_many_requests
    assert response.headers["Retry-After"].to_i.positive?
    post "/session", params: { session: { email_address: EMAIL, password: "wrong" } }, as: :json
    assert_response :too_many_requests
    assert User.exists?(@user.id)
    travel 16.minutes do
      native = UserSession.issue(@user.reload, "native")
      delete_natively(native)
      assert_response :no_content
    end
  end

  test "a password reset after the check wins over a deletion in flight" do
    user_session = UserSession.find_by!(token_digest: Digest::SHA256.hexdigest(UserSession.issue(@user, "native")))
    stale = User.find(@user.id)
    stale.define_singleton_method(:with_lock) do |&block|
      User.find(id).update!(password: "a new long passphrase")
      super(&block)
    end
    user_session.define_singleton_method(:user) { stale }
    refute User.delete_with_password(user_session, PASSWORD)
    assert User.exists?(@user.id)
    assert_empty AccountDeletionNotice.all
  end

  test "the deletion confirmation is retried after a transport failure" do
    AccountDeletionNotice.create!(email_address: EMAIL, available_at: Time.current)
    previous_method = AccountMailer.delivery_method
    AccountMailer.add_delivery_method(:deletion_outage, OfflineSmtp)
    AccountMailer.delivery_method = :deletion_outage
    assert AccountDeletionNotice.deliver_next
    assert_equal 1, AccountDeletionNotice.sole.attempts
    refute AccountDeletionNotice.deliver_next
    AccountMailer.delivery_method = :test
    travel 2.seconds do
      assert AccountDeletionNotice.deliver_next
      assert_empty AccountDeletionNotice.all
      assert_equal [EMAIL], ActionMailer::Base.deliveries.last.to
    end
  ensure
    AccountMailer.delivery_method = previous_method
  end
end
