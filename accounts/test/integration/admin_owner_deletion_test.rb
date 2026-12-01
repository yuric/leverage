require "test_helper"
require_relative "../support/admin_browser"

class AdminOwnerDeletionTest < ActionDispatch::IntegrationTest
  include AdminBrowser

  setup do
    @admin = account("deleting-admin@example.test", role: "admin")
    account("other-admin@example.test", role: "admin")
  end

  test "the owner web form refuses an admin deleting themselves even with another admin" do
    sign_in(@admin)
    submit_form new_account_deletion_path, account_deletion_path,
      account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" }
    assert_response :forbidden
    assert_select '[role="status"]', text: "You cannot delete your own admin account."
    assert_equal 2, User.where(role: "admin").count
    assert_empty AccountDeletionNotice.all
    get "/admin"
    assert_response :success
  end

  test "native owner deletion requires the password and then refuses self deletion for admins" do
    bearer = { "Authorization" => "Bearer #{UserSession.issue(@admin, "native")}" }
    post account_deletion_path, params: { account_deletion: { password: "incorrect", confirmation: "delete" } },
      headers: bearer, as: :json
    assert_response :forbidden
    assert_equal "Check your password.", response.parsed_body.fetch("error")
    post account_deletion_path, params: { account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" } },
      headers: bearer, as: :json
    assert_response :forbidden
    assert_equal({ "error" => "You cannot delete your own admin account.", "code" => "admin_self_deletion" }, response.parsed_body)
    assert_equal 2, User.where(role: "admin").count
    assert_empty AccountDeletionNotice.all
    get session_path, headers: bearer, as: :json
    assert_response :success
  end
end
