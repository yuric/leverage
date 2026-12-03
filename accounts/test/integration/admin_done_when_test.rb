require "test_helper"
require "rake"
require "active_job/test_helper"
require_relative "../support/admin_browser"

# docs/admin/PRD.md, Done when 1, 3 and 7: the operator command and /admin
# joined, the Mac signed out by each credential change, and no typed password
# in the change log.
class AdminDoneWhenTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include StripeStub
  include ActiveJob::TestHelper

  setup do
    @admin = account("operator@example.test", role: "admin")
    @owner = account("owner@example.test")
  end

  def native_token(user)
    post session_path, params: { session: { email_address: user.email_address, password: AdminBrowser::PASSWORD } }, as: :json
    assert_response :created
    { "Authorization" => "Bearer #{response.parsed_body.fetch('token')}" }
  end

  def run_make_admin(email)
    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:make_admin")
    saved = ENV["EMAIL"]
    ENV["EMAIL"] = email
    Rake::Task["accounts:make_admin"].execute
  ensure
    saved.nil? ? ENV.delete("EMAIL") : ENV["EMAIL"] = saved
  end

  test "an account the operator command promotes opens /admin, a user gets 403 and a visitor the sign-in page" do
    get "/admin"
    assert_redirected_to new_session_path

    sign_in(@owner)
    get "/admin"
    assert_response :forbidden

    run_make_admin("owner@example.test")
    assert @owner.reload.admin?
    get "/admin"
    assert_response :success
  end

  test "an admin's email change ends the account's native session on the Mac" do
    native = native_token(@owner)
    get session_path, headers: native, as: :json
    assert_response :success

    sign_in(@admin)
    admin_patch admin_user_path(@owner), only: "email_address", user: { email_address: "renamed@example.test" }
    assert_redirected_to admin_user_path(@owner)
    assert_equal "renamed@example.test", @owner.reload.email_address

    get session_path, headers: native, as: :json
    assert_response :unauthorized
  end

  test "an admin's password change ends the account's native session on the Mac" do
    native = native_token(@owner)
    get session_path, headers: native, as: :json
    assert_response :success

    sign_in(@admin)
    admin_patch admin_user_path(@owner), only: "password", user: { password: "another synthetic passphrase" }
    assert_redirected_to admin_user_path(@owner)
    assert @owner.reload.authenticate("another synthetic passphrase")

    get session_path, headers: native, as: :json
    assert_response :unauthorized
  end

  test "an image uploaded through the profile form's own fields is saved, then reset to the default" do
    sign_in(@admin)
    get admin_user_path(@owner)
    assert_select "form[enctype='multipart/form-data'] input[type=file][name='user[image]']"
    assert_select "form[enctype='multipart/form-data'] button[name=only][value=image]"

    admin_patch admin_user_path(@owner), only: "image",
      user: { image: fixture_file_upload("profile.png", "image/png", true) }
    assert_response :see_other
    assert @owner.reload.image.attached?
    blob = @owner.image.blob

    get admin_user_path(@owner)
    assert_select "form#use-default-image[action=?]", image_admin_user_path(@owner)
    perform_enqueued_jobs { admin_delete image_admin_user_path(@owner) }
    assert_response :see_other
    assert_not @owner.reload.image.attached?
    assert_not blob.service.exist?(blob.key)
  end

  test "a typed password lands in no column of any change-log row" do
    marker = "zq-marker-passphrase-7731"
    sign_in(@admin)
    admin_patch admin_user_path(@owner), only: "password", user: { password: marker }
    assert_redirected_to admin_user_path(@owner)
    assert @owner.reload.authenticate(marker)

    rows = AdminChange.connection.select_rows("SELECT * FROM admin_changes")
    assert_not_empty rows
    rows.flatten.each { |value| assert_not_includes value.to_s, marker }
    whole = AdminChange.connection.select_value("SELECT string_agg(t::text, ' ') FROM admin_changes t")
    assert_not_includes whole.to_s, marker
    assert_equal [ "password" ], AdminChange.where(target_id: @owner.id).pluck(:field)
  end
end
