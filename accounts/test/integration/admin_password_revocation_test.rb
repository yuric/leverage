require "test_helper"
require_relative "../support/admin_browser"

# docs/admin/PRD.md, Done when 3: "a password or email change signs the
# account out on the web and on the Mac". A change of the password alone,
# made by an admin on another account, ends that account's browser session
# and its native (Mac) session, each used the way its client uses it.
class AdminPasswordRevocationTest < ActionDispatch::IntegrationTest
  include AdminBrowser

  test "an admin's change of another account's password alone signs it out on the web and on the Mac" do
    admin = account("operator@example.test", role: "admin")
    owner = account("owner@example.test")

    post session_path, params: { session: { email_address: owner.email_address, password: AdminBrowser::PASSWORD } }, as: :json
    assert_response :created
    native = { "Authorization" => "Bearer #{response.parsed_body.fetch('token')}" }
    get session_path, headers: native, as: :json
    assert_response :success

    browser = open_session
    browser.extend(AdminBrowser)
    browser.sign_in(owner)
    browser.get account_path
    browser.assert_response :success

    sign_in(admin)
    admin_patch admin_user_path(owner), only: "password", user: { password: "a new synthetic passphrase" }
    assert_redirected_to admin_user_path(owner)
    assert_equal "owner@example.test", owner.reload.email_address
    assert owner.authenticate("a new synthetic passphrase")
    assert_equal [ "password" ], AdminChange.where(target_id: owner.id).pluck(:field)

    get session_path, headers: native, as: :json
    assert_response :unauthorized
    browser.get account_path
    browser.assert_redirected_to new_session_path
    assert_empty UserSession.where(user: owner)
  end
end
