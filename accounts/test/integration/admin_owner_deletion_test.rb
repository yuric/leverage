require "test_helper"
require_relative "../support/admin_browser"

class AdminOwnerDeletionTest < ActionDispatch::IntegrationTest
  include AdminBrowser

  LAST_ADMIN_MESSAGE = "You are the only admin. Make another account an admin before deleting yours."

  setup do
    @admin = account("deleting-admin@example.test", role: "admin")
  end

  test "the owner web form refuses deletion when the other admins cannot sign in" do
    add_unusable_admins
    sign_in(@admin)

    submit_form new_account_deletion_path, account_deletion_path,
      account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" }

    assert_response :forbidden
    assert_select '[role="status"]', text: LAST_ADMIN_MESSAGE
    assert User.exists?(@admin.id)
    assert_equal 3, User.where(role: "admin").count
    assert_empty AccountDeletionNotice.all
    get "/admin"
    assert_response :success
  end

  test "the owner web form deletes an admin when another admin can sign in" do
    other = account("other-admin@example.test", role: "admin")
    sign_in(@admin)

    submit_form new_account_deletion_path, account_deletion_path,
      account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" }

    assert_response :see_other
    assert_redirected_to new_session_path
    follow_redirect!
    assert_select '[role="status"]', text: "Your Leverage account is deleted. A confirmation is on its way to your email."
    refute User.exists?(@admin.id)
    assert_equal [other.id], User.where(role: "admin").pluck(:id)
    notice = AccountDeletionNotice.sole
    assert_equal @admin.email_address, notice.email_address
    refute notice.by_admin?
    get account_path
    assert_redirected_to new_session_path
  end

  test "the owner deletion form preserves its origin for Rails CSRF protection" do
    sign_in(@admin)
    get new_account_deletion_path
    assert_response :success
    assert_equal "same-origin", response.headers["Referrer-Policy"]
    token = css_select("input[name=authenticity_token]").sole["value"]
    post account_deletion_path, params: {
      authenticity_token: token, account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" }
    }, headers: { "Origin" => "https://elsewhere.example.test" }
    assert_response :unprocessable_entity
    assert User.exists?(@admin.id)
  end

  test "native owner deletion refuses deletion when the other admins cannot sign in" do
    add_unusable_admins
    bearer = { "Authorization" => "Bearer #{UserSession.issue(@admin, "native")}" }

    post account_deletion_path, params: { account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" } },
      headers: bearer, as: :json

    assert_response :forbidden
    assert_equal({ "error" => LAST_ADMIN_MESSAGE, "code" => "last_admin" }, response.parsed_body)
    assert User.exists?(@admin.id)
    assert_equal 3, User.where(role: "admin").count
    assert_empty AccountDeletionNotice.all
    get session_path, headers: bearer, as: :json
    assert_response :success
  end

  test "native owner deletion requires the password and succeeds when another admin can sign in" do
    other = account("other-admin@example.test", role: "admin")
    bearer = { "Authorization" => "Bearer #{UserSession.issue(@admin, "native")}" }
    post account_deletion_path, params: { account_deletion: { password: "incorrect", confirmation: "delete" } },
      headers: bearer, as: :json
    assert_response :forbidden
    assert_equal "Check your password.", response.parsed_body.fetch("error")
    assert User.exists?(@admin.id)

    post account_deletion_path, params: { account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" } },
      headers: bearer, as: :json

    assert_response :no_content
    refute User.exists?(@admin.id)
    assert_equal [other.id], User.where(role: "admin").pluck(:id)
    notice = AccountDeletionNotice.sole
    assert_equal @admin.email_address, notice.email_address
    refute notice.by_admin?
    get session_path, headers: bearer, as: :json
    assert_response :unauthorized
  end

  private

  def add_unusable_admins
    account("locked-admin@example.test", role: "admin", disabled_at: Time.current)
    account("unverified-admin@example.test", role: "admin", verified_at: nil)
  end
end
