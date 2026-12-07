require "test_helper"
require_relative "../support/admin_browser"

class AdminAccountsTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include StripeStub

  ACCOUNT_CSP = "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"
  ADMIN_CSP = "default-src 'none'; style-src 'self'; script-src 'self'; img-src 'self'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"

  setup do
    @admin = account("operator@example.test", role: "admin")
    @ada = account("lane@example.test", first_name: "Ada", last_name: "Lane")
    @path = "/admin/users/#{@ada.id}"
  end

  test "admin access requires a usable browser admin and preserves the account page policy" do
    get "/admin"
    assert_redirected_to new_session_path
    assert_equal ADMIN_CSP, response.headers["Content-Security-Policy"]
    get "/session/new"
    assert_equal ACCOUNT_CSP, response.headers["Content-Security-Policy"]
    get "/admin", as: :json
    assert_response :not_acceptable
    patch @path, params: { user: { first_name: "Denied" } }, headers: { "Authorization" => "Bearer synthetic" }
    assert_response :not_acceptable
    assert_equal ADMIN_CSP, response.headers["Content-Security-Policy"]
    sign_in(@ada)
    get "/admin/settings"
    assert_response :forbidden
    sign_in(@admin)
    get "/admin"
    assert_response :success
    assert_equal ADMIN_CSP, response.headers["Content-Security-Policy"]
    get "/admin/unknown-route"
    assert_response :not_found
    assert_equal ADMIN_CSP, response.headers["Content-Security-Policy"]
    patch @path, params: { user: { first_name: "Missing CSRF" } }
    assert_response :unprocessable_entity
    assert_equal ADMIN_CSP, response.headers["Content-Security-Policy"]
    @admin.update!(verified_at: nil)
    get "/admin"
    assert_response :forbidden
    @admin.update!(verified_at: Time.current, disabled_at: Time.current)
    get @path
    assert_response :forbidden
    get "/rails/active_storage/blobs/redirect/example/file.png"
    assert_response :not_found
  end

  test "sign-in and admin form pages preserve same-origin submissions while protecting cross-site requests" do
    get "/session/new"
    assert_equal "same-origin", response.headers["Referrer-Policy"]
    sign_in(@admin)
    get @path
    assert_equal "same-origin", response.headers["Referrer-Policy"]
    token = css_select("meta[name=csrf-token]").sole["content"]
    patch @path, params: { user: { first_name: "Wrong origin" }, authenticity_token: token },
      headers: { "Origin" => "https://elsewhere.example.test" }
    assert_response :unprocessable_entity
    assert_equal "Ada", @ada.reload.first_name
    get "/account"
    assert_equal "same-origin", response.headers["Referrer-Policy"]
    assert_equal ACCOUNT_CSP, response.headers["Content-Security-Policy"]
  end

  test "users page searches prefixes, counts all accounts and pages newest first" do
    40.times { |i| account("test#{i}@example.test") }
    @ada.update!(disabled_at: Time.current)
    sign_in(@admin)
    get "/admin"
    assert_select "tbody tr", 40
    assert_select "tbody a", text: "Apps", count: 40
    assert_select "[role=status], nav, p", /1–40 of 42/
    assert_match(/42 accounts/i, response.body)
    assert_match(/1 locked/i, response.body)
    assert_includes css_select("tbody tr").first.text, "test39@example.test"
    get "/admin", params: { page: 2 }
    assert_select "tbody tr", 2
    assert_select "tbody", /Locked/
    assert_select "tbody", /Unlock/
    assert_match(/41–42 of 42/, response.body)
    %w[LANE ADa LaN].each do |prefix|
      get "/admin", params: { q: prefix }
      assert_select "tbody tr", 1
      assert_select "tbody", /Ada Lane/
    end
    # An @ appears in no name, so these find the account by its email alone.
    %w[lane@ LANE@EXAMPLE.TEST].each do |prefix|
      get "/admin", params: { q: prefix }
      assert_select "tbody tr", 1
      assert_select "tbody", /Ada Lane/
    end
    get "/admin", params: { q: "ne@" }
    assert_select "[role=status]", "No account matches ‘ne@’."
    assert_select "a", "Clear search"
    get "/admin", params: { q: "%" }
    assert_select "[role=status]", "No account matches ‘%’."
  end

  test "rendering plans uses a constant number of subscription queries" do
    sign_in(@admin)
    counts = [2, 9].map do |size|
      account("row#{User.count}@example.test") while User.count < size
      reads = 0
      count = ->(*args) { reads += 1 if args.last[:sql].match?(/SELECT.*FROM "subscriptions"/i) }
      ActiveSupport::Notifications.subscribed(count, "sql.active_record") { get "/admin" }
      assert_response :success
      reads
    end
    assert_equal [1, 1], counts
  end

  test "a profile save keeps the names out of the logs" do
    sign_in(@admin)
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(logger)
    begin
      admin_patch @path, user: { first_name: "Zephyrine", last_name: "Quillfeather" }
      assert_response :redirect
      log = io.string
      assert_includes log, "PATCH \"#{@path}\""
      assert_not_includes log, "Zephyrine"
      assert_not_includes log, "Quillfeather"
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
    assert_equal "Zephyrine", @ada.reload.first_name
  end

  test "profile saves all changed fields except plan and can save one field" do
    sign_in(@admin)
    admin_patch @path, user: { first_name: "Eve", last_name: "Stone", email_address: "eve@example.test", role: "admin", plan: "plus" }
    follow_redirect!
    assert_select "[role=status]", "Saved Eve Stone’s profile."
    assert @ada.reload.admin?
    assert @ada.verified_at?
    assert_equal "eve@example.test", @ada.email_address
    assert_equal %w[email_address first_name last_name role], AdminChange.where(target_id: @ada.id).pluck(:field).sort
    admin_patch @path, only: "last_name", user: { first_name: "Ignored", last_name: "King" }
    assert_equal "Eve King", @ada.reload.display_name
    admin_patch @path, user: { first_name: "", last_name: "" }
    assert_equal "eve@example.test", @ada.reload.display_name
    assert_equal "E", @ada.initials
  end

  test "invalid profile changes preserve the entered fields and report the duplicate email or short password" do
    sign_in(@admin)
    admin_patch @path, user: { first_name: "Keep me", email_address: @admin.email_address }
    assert_response :unprocessable_entity
    assert_select "input[name='user[first_name]'][value='Keep me']"
    assert_select "body", /Another account uses this email\./
    assert_equal "Ada", @ada.reload.first_name
    admin_patch @path, only: "password", user: { password: "short" }
    assert_response :unprocessable_entity
    assert_select "body", /12 characters/
    assert @ada.reload.authenticate(AdminBrowser::PASSWORD)
  end

  test "own password change signs the operator out and self lock demotion and delete are forbidden" do
    sign_in(@admin)
    path = "/admin/users/#{@admin.id}"
    admin_patch "#{path}/lock", confirmed: "1"
    assert_response :forbidden
    admin_patch path, user: { role: "user" }
    assert_response :forbidden
    admin_delete path, typed_email: @admin.email_address
    assert_response :forbidden
    admin_patch path, only: "password", user: { password: "replacement passphrase" }
    assert @admin.reload.authenticate("replacement passphrase")
    get "/admin"
    assert_redirected_to new_session_path
  end

  test "confirmation pages dispatch only to read actions and leave the account intact" do
    sign_in(@admin)
    pages = { "lock" => "confirm_lock", "confirm_delete" => "confirm_delete" }
    pages.each do |path, action|
      assert_recognizes({ controller: "admin/users", action: action, id: @ada.id },
        { path: "#{@path}/#{path}", method: :get })
      head "#{@path}/#{path}"
      assert_response :success
      get "#{@path}/#{path}", params: { confirmed: "1" }
      assert_response :success
      assert_nil @ada.reload.disabled_at
      assert_empty AdminChange.where(target_id: @ada.id)
    end
    get @path
    assert_response :success
    head @path
    assert_response :success
    assert User.exists?(@ada.id)
  end

  test "only submitted form fields confirm a change" do
    sign_in(@admin)
    admin_patch lock_admin_user_path(@ada, confirmed: "1")
    assert_response :unprocessable_entity
    admin_delete admin_user_path(@ada, typed_email: @ada.email_address)
    assert_response :unprocessable_entity
    assert_nil @ada.reload.disabled_at
    assert_empty AdminChange.where(target_id: @ada.id)
  end

  test "lock requires confirmation, revokes native grants and sessions, and unlock restores sign-in" do
    sign_in(@admin)
    native = UserSession.issue(@ada, "native")
    grant = WorkspaceGrant.issue(native)
    assert grant
    admin_patch "#{@path}/lock"
    assert_response :unprocessable_entity
    assert_nil @ada.reload.disabled_at
    admin_patch "#{@path}/lock", confirmed: "1"
    assert @ada.reload.disabled_at?
    assert_nil UserSession.lookup(native, "native")
    assert_nil WorkspaceGrant.redeem(grant)
    assert_nil UserSession.sign_in(@ada.email_address, AdminBrowser::PASSWORD, "browser")
    admin_patch "#{@path}/unlock"
    assert UserSession.sign_in(@ada.email_address, AdminBrowser::PASSWORD, "browser")
    assert_equal 2, AdminChange.where(actor_id: @admin.id, target_id: @ada.id).count
  end

  test "typed email must match exactly and admin deletion sends its own notice" do
    sign_in(@admin)
    admin_delete @path, typed_email: @ada.email_address.upcase
    assert_response :unprocessable_entity
    assert User.exists?(@ada.id)
    admin_delete @path, typed_email: @ada.email_address
    assert_not User.exists?(@ada.id)
    assert AccountDeletionNotice.deliver_next
    mail = ActionMailer::Base.deliveries.last
    assert_equal [@ada.email_address], mail.to
    assert_equal "Your Leverage account was deleted by the Leverage team. It can't be recovered.\n\n" \
      "If you have a question about it, write to info@ageoflever.com.", mail.body.decoded.strip
    assert AdminChange.exists?(actor_id: @admin.id, target_id: @ada.id, field: "delete")
  end

  test "subscription and unavailable checkout refuse admin deletion with the operator messages" do
    sign_in(@admin)
    row = Subscription.create!(user: @ada, livemode: false, plan: "plus", stripe_created_at: Time.current,
      stripe_subscription_id: "sub_test_1", status: "active")
    admin_delete @path, typed_email: @ada.email_address
    assert_response :conflict
    assert_select "[role=status]", "Ada still has a running subscription. Choose End at period end first, then delete the account."
    row.update!(status: "incomplete")
    admin_delete @path, typed_email: @ada.email_address
    assert_response :conflict
    assert_select "[role=status]", "Ada's subscription is waiting for its first payment, so the account was not deleted. " \
      "If it stays unpaid, Stripe ends it by itself in about a day. If deletion is still refused after that, the owner can " \
      "see every subscription in Stripe's billing portal."
    row.destroy!
    CheckoutAttempt.create!(user: @ada, livemode: false, plan: "plus", stripe_session_id: "cs_test_1", expires_at: 1.hour.from_now)
    ENV.delete("STRIPE_SECRET_KEY")
    admin_delete @path, typed_email: @ada.email_address
    assert_response :service_unavailable
    assert_select "[role=status]", "Stripe didn't answer, so the account was not deleted. Try again in a few minutes."
    assert User.exists?(@ada.id)
  end

  test "a live service refuses admin deletion while a sandbox Checkout may still be paid, and keeps its row" do
    sign_in(@admin)
    attempt = CheckoutAttempt.create!(user: @ada, livemode: false, plan: "plus", stripe_session_id: "cs_test_1", expires_at: 1.hour.from_now)
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    admin_delete @path, typed_email: @ada.email_address
    assert_response :service_unavailable
    assert_select "[role=status]", /Ada has a sandbox Stripe checkout that the live key can't close/
    assert User.exists?(@ada.id)
    assert CheckoutAttempt.exists?(attempt.id)
    assert_not_requested :any, /stripe\.com/
  end

  test "a service without a live key refuses admin deletion while a live Checkout is open, and keeps its row" do
    sign_in(@admin)
    attempt = CheckoutAttempt.create!(user: @ada, livemode: true, plan: "plus", stripe_session_id: "cs_live_1", expires_at: 1.day.from_now)
    admin_delete @path, typed_email: @ada.email_address
    assert_response :service_unavailable
    assert_select "[role=status]", /Ada has live Stripe billing that this service, without a live Stripe key, can't check or close/
    assert_select "[role=status]", /back on a live key/
    assert User.exists?(@ada.id)
    assert CheckoutAttempt.exists?(attempt.id)
    assert_not_requested :any, /stripe\.com/
  end

  test "admin deletion goes through once a sandbox Checkout has lapsed, with no Stripe call" do
    sign_in(@admin)
    attempt = CheckoutAttempt.create!(user: @ada, livemode: false, plan: "plus", stripe_session_id: "cs_test_1", expires_at: 1.hour.from_now)
    ENV["STRIPE_SECRET_KEY"] = "sk_" + "live_" + SecureRandom.alphanumeric(24)
    admin_delete @path, typed_email: @ada.email_address
    assert_response :service_unavailable
    assert User.exists?(@ada.id)

    attempt.update_columns(expires_at: 1.second.ago)
    admin_delete @path, typed_email: @ada.email_address
    assert_response :see_other
    assert_not User.exists?(@ada.id)
    assert_not CheckoutAttempt.exists?(attempt.id)
    assert_not_requested :any, /stripe\.com/
  end
end
