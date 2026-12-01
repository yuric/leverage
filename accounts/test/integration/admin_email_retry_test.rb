require "test_helper"
require_relative "../support/admin_browser"

class AdminEmailRetryTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include StripeStub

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
