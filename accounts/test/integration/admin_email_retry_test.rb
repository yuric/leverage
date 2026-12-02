require "test_helper"
require_relative "../support/admin_browser"

class AdminEmailRetryTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include StripeStub

  test "a failed retry shows that Stripe email is still pending" do
    admin = account("operator@example.test", role: "admin")
    owner = account("changed@example.test", stripe_email_pending: true)
    sign_in(admin)
    StripeCustomer.create!(user: owner, livemode: false, customer_id: "cus_test_email")
    failure = stub_stripe(:post, "/customers/cus_test_email",
      { error: { type: "api_error", message: "Email update failed" } }, status: 400)
    path = admin_user_path(owner)
    admin_patch path, only: "retry"
    assert_requested failure
    assert_redirected_to path
    follow_redirect!
    assert_select '[role="status"]', text: "Stripe didn't answer, so the Stripe email is still pending."
    assert_select '[role="status"]', text: /Saved .*profile/, count: 0
    assert owner.reload.stripe_email_pending?
    assert_empty AdminChange.where(target_id: owner.id)
  end

  test "saving another field reports a failed retry of the pending Stripe email" do
    admin = account("operator@example.test", role: "admin")
    owner = account("changed@example.test", stripe_email_pending: true)
    sign_in(admin)
    StripeCustomer.create!(user: owner, livemode: false, customer_id: "cus_test_email")
    failure = stub_stripe(:post, "/customers/cus_test_email",
      { error: { type: "api_error", message: "Email update failed" } }, status: 400)
    path = admin_user_path(owner)

    admin_patch path, only: "first_name", user: { first_name: "Updated" }
    assert_requested failure
    assert_redirected_to path
    follow_redirect!
    assert_select '[role="status"]', text: "Stripe didn't answer, so the Stripe email is still pending."
    assert_select '[role="status"]', text: /Saved .*profile/, count: 0
    assert_equal "Updated", owner.reload.first_name
    assert owner.stripe_email_pending?
    assert_equal ["first_name"], AdminChange.where(target_id: owner.id).pluck(:field)
  end

  test "unlocking an account with a pending Stripe email shows the saved notice" do
    admin = account("operator@example.test", role: "admin")
    owner = account("changed@example.test", stripe_email_pending: true, disabled_at: Time.current)
    sign_in(admin)

    admin_patch unlock_admin_user_path(owner)
    assert_redirected_to admin_user_path(owner)
    follow_redirect!
    assert_select '[role="status"]', text: "Saved changed@example.test’s profile."
    assert_select '[role="status"]', text: "Stripe didn't answer, so the Stripe email is still pending.", count: 0
    assert_nil owner.reload.disabled_at
    assert owner.stripe_email_pending?
  end

  test "changing an unverified account email queues verification for the new address" do
    admin = account("operator@example.test", role: "admin")
    owner = account("original@example.test", verified_at: nil)
    AccountMailRequest.enqueue(owner, "verify")
    old_token = owner.generate_token_for(:verify)
    old_request = AccountMailRequest.where(user: owner, purpose: "verify").sole
    sign_in(admin)

    admin_patch admin_user_path(owner), only: "email_address", user: { email_address: "changed@example.test" }
    assert_redirected_to admin_user_path(owner)
    assert_nil User.find_by_token_for(:verify, old_token)
    refute AccountMailRequest.exists?(old_request.id)
    url = next_mail_link
    assert_equal ["changed@example.test"], ActionMailer::Base.deliveries.last.to
    token = Rack::Utils.parse_query(url.query).fetch("token")
    submit_form url.request_uri, verification_path, verification: { token: token, password: AdminBrowser::PASSWORD }
    assert_redirected_to new_session_path
    assert owner.reload.verified_at?
  end

  test "email edits to verified or locked accounts and password-only edits do not queue verification mail" do
    admin = account("operator@example.test", role: "admin")
    verified = account("verified@example.test")
    locked = account("locked@example.test", verified_at: nil, disabled_at: Time.current)
    unverified = account("unverified@example.test", verified_at: nil)
    AccountMailRequest.enqueue(unverified, "verify")
    sign_in(admin)

    admin_patch admin_user_path(verified), only: "email_address", user: { email_address: "updated-verified@example.test" }
    assert_redirected_to admin_user_path(verified)
    admin_patch admin_user_path(locked), only: "email_address", user: { email_address: "updated-locked@example.test" }
    assert_redirected_to admin_user_path(locked)
    admin_patch admin_user_path(unverified), only: "password", user: { password: "a new synthetic passphrase" }
    assert_redirected_to admin_user_path(unverified)
    assert verified.reload.verified_at?
    assert_empty AccountMailRequest.where(purpose: "verify")
  end

  test "restoring a previous unverified email queues fresh mail and leaves its old link invalid" do
    admin = account("operator@example.test", role: "admin")
    owner = account("original@example.test", verified_at: nil)
    AccountMailRequest.enqueue(owner, "verify")
    old_token = owner.generate_token_for(:verify)
    assert_equal Digest::SHA256.hexdigest([owner.email_address, owner.password_salt, false].join("\0")), owner.link_state
    sign_in(admin)
    path = admin_user_path(owner)

    admin_patch path, only: "email_address", user: { email_address: "temporary@example.test" }
    assert_redirected_to path
    admin_patch path, only: "email_address", user: { email_address: "original@example.test" }
    assert_redirected_to path

    url = next_mail_link
    assert_equal ["original@example.test"], ActionMailer::Base.deliveries.last.to
    assert_nil User.find_by_token_for(:verify, old_token)
    token = Rack::Utils.parse_query(url.query).fetch("token")
    submit_form url.request_uri, verification_path, verification: { token: token, password: AdminBrowser::PASSWORD }
    assert_redirected_to new_session_path
    assert owner.reload.verified_at?
  end

  test "a failed Stripe email update can be retried through the profile's Retry form" do
    admin = account("operator@example.test", role: "admin")
    owner = account("original@example.test")
    sign_in(admin)
    StripeCustomer.create!(user: owner, livemode: false, customer_id: "cus_test_email")
    failure = stub_stripe(:post, "/customers/cus_test_email",
      { error: { type: "api_error", message: "Email update failed" } }, status: 400)

    path = admin_user_path(owner)
    admin_patch path, only: "email_address", user: { email_address: "changed@example.test" }
    assert_requested failure
    assert_redirected_to path
    follow_redirect!
    assert_response :success
    assert_equal "changed@example.test", owner.reload.email_address
    assert owner.stripe_email_pending?
    assert_select '[role="status"]', text: "Stripe still has the old email."

    # Submit exactly the controls belonging to Retry, including the CSRF
    # token and Rails' method override, just as a browser without JS does.
    button = css_select("button").find { |node| node.text.strip == "Retry" }
    assert button
    assert_equal "submit", button["type"]
    form = css_select("form").find { |node| node["id"] == button["form"] }
    assert form
    assert_equal "post", form["method"]
    assert_equal path, form["action"]
    fields = form.css("input[name]").to_h { |input| [input["name"], input["value"]] }
    assert_equal "patch", fields.fetch("_method")
    assert_equal "retry", fields.fetch("only")
    assert fields.fetch("authenticity_token").present?
    retry_call = stub_stripe(:post, "/customers/cus_test_email") do |request|
      assert_equal({ "email" => "changed@example.test" }, stripe_form(request))
      customer_object("cus_test_email")
    end
    post form["action"], params: fields
    assert_requested retry_call, times: 2
    assert_redirected_to path
    follow_redirect!
    assert_response :success
    refute owner.reload.stripe_email_pending?
    assert_select '[role="status"]', text: "Stripe still has the old email.", count: 0
    assert_select "button", text: "Retry", count: 0
    assert_equal ["email_address"], AdminChange.where(target_id: owner.id).pluck(:field)
  end

  test "changing the admin's own email revokes the signed-in browser and native sessions" do
    admin = account("former-admin@example.test", role: "admin")
    post session_path, params: { session: { email_address: admin.email_address, password: AdminBrowser::PASSWORD } }, as: :json
    assert_response :created
    native = { "Authorization" => "Bearer #{response.parsed_body.fetch('token')}" }
    sign_in(admin)
    admin_patch admin_user_path(admin), only: "email_address", user: { email_address: "current-admin@example.test" }
    assert_redirected_to admin_user_path(admin)
    assert_equal "current-admin@example.test", admin.reload.email_address
    assert admin.verified_at?
    follow_redirect!
    assert_redirected_to new_session_path
    get session_path, headers: native, as: :json
    assert_response :unauthorized
    assert_empty UserSession.where(user: admin)
    assert_equal ["former-admin@example.test"], EmailChangeNotice.pluck(:email_address)
  end
end
