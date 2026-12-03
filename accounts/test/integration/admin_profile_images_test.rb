require "test_helper"
require "active_job/test_helper"
require_relative "../support/admin_browser"

class AdminProfileImagesTest < ActionDispatch::IntegrationTest
  include AdminBrowser
  include ActiveJob::TestHelper

  setup do
    @operator = account("image-admin@example.test", role: "admin")
    @owner = account("image-owner@example.test", first_name: "Ada", last_name: "Lane")
    @profile = admin_user_path(@owner)
    @image = image_admin_user_path(@owner)
    sign_in(@operator)
  end

  test "PNG and JPEG are saved from bytes and stream only to an admin browser" do
    admin_patch @profile, user: { first_name: "Alice", image: fixture_file_upload("profile.png", "image/jpeg", true) }
    assert_response :see_other
    assert_equal "Alice", @owner.reload.first_name
    old = @owner.image.blob
    assert_image_response("profile.png", "image/png")

    perform_enqueued_jobs do
      put @image, params: { user: { image: fixture_file_upload("profile.jpg", "image/png", true) }, authenticity_token: admin_token }
    end
    assert_response :see_other
    assert_not old.service.exist?(old.key)
    assert_image_response("profile.jpg", "image/jpeg")

    blob = @owner.reload.image.blob
    get "/rails/active_storage/blobs/redirect/#{blob.signed_id}/#{blob.filename}"
    assert_response :not_found
    get @image, headers: { "Authorization" => "Bearer synthetic" }
    assert_response :not_acceptable
    open_session do |visitor|
      visitor.host! "accounts.example.test"
      visitor.get @image
      visitor.assert_redirected_to new_session_path
    end
    sign_in(@owner)
    get @image
    assert_response :forbidden
  end

  test "rejected profile image preserves every saved field and the stored image" do
    put @image, params: { user: { image: fixture_file_upload("profile.png", "image/png", true) }, authenticity_token: admin_token }
    assert_response :see_other
    old = @owner.reload.image.blob

    ["<svg/>".b, File.binread(file_fixture("profile.png")) + "x" * 5.megabytes].each do |bytes|
      Tempfile.create(binmode: true) do |file|
        file.write(bytes)
        file.flush
        uploaded = Rack::Test::UploadedFile.new(file.path, "image/png", true, original_filename: "profile.png")
        assert_no_difference("AdminChange.count") do
          admin_patch @profile, user: { first_name: "Changed", image: uploaded }
        end
      end
      assert_response :unprocessable_entity
      assert_select "p", "Use a PNG or JPEG up to 5 MB."
      assert_equal "Ada", @owner.reload.first_name
      assert_equal old.id, @owner.image.blob.id
      assert old.service.exist?(old.key)
    end
  end

  test "Use default purges the stored file and returns to the initials" do
    put @image, params: { user: { image: fixture_file_upload("profile.png", "image/png", true) }, authenticity_token: admin_token }
    assert_response :see_other
    current = @owner.reload.image.blob

    perform_enqueued_jobs { admin_delete @image }
    assert_response :see_other
    assert_not @owner.reload.image.attached?
    assert_not current.service.exist?(current.key)
    follow_redirect!
    assert_select ".avatar", "AL"
    get @image
    assert_response :not_found
    assert_equal ["image", "image"], AdminChange.where(target_id: @owner.id).pluck(:field)
    # The upload and Use default each name the admin who made them (AD-17).
    assert_equal [[@operator.id, @owner.id, "image"]] * 2, AdminChange.pluck(:actor_id, :target_id, :field)
  end

  test "owner deletion commits and redirects when image cleanup fails" do
    with_failed_image_cleanup do
      sign_in(@owner)
      submit_form new_account_deletion_path, account_deletion_path,
        account_deletion: { password: AdminBrowser::PASSWORD, confirmation: "delete" }
      assert_response :see_other
      assert_redirected_to new_session_path
      assert_not User.exists?(@owner.id)
      assert_not AccountDeletionNotice.sole.by_admin?
    end
  end

  test "admin deletion commits its audit and redirects when image cleanup fails" do
    with_failed_image_cleanup do
      admin_delete @profile, typed_email: @owner.email_address
      assert_response :see_other
      assert_redirected_to admin_users_path
      assert_not User.exists?(@owner.id)
      assert AccountDeletionNotice.sole.by_admin?
      assert AdminChange.exists?(actor_id: @operator.id, target_id: @owner.id, field: "delete")
    end
  end

  test "replacement serves the new image even when cleanup of the old image fails" do
    with_failed_image_cleanup do
      admin_patch @profile, user: { image: fixture_file_upload("profile.jpg", "image/jpeg", true) }
      assert_response :see_other
      assert_redirected_to @profile
      assert_image_response("profile.jpg", "image/jpeg")
    end
  end

  test "Use default clears the attachment even when image cleanup fails" do
    with_failed_image_cleanup do
      admin_delete @image
      assert_response :see_other
      assert_redirected_to @profile
      assert_not @owner.reload.image.attached?
    end
  end

  private

  def with_failed_image_cleanup
    put @image, params: { user: { image: fixture_file_upload("profile.png", "image/png", true) }, authenticity_token: admin_token }
    assert_response :see_other
    blob = @owner.reload.image.blob
    service = blob.service
    original_delete = service.method(:delete)
    original_adapter = ActiveStorage::PurgeJob.queue_adapter
    ActiveStorage::PurgeJob.queue_adapter = :inline
    attempts = []
    service.define_singleton_method(:delete) do |key|
      if key == blob.key
        attempts << key
        raise Aws::Errors::MissingCredentialsError
      end
      original_delete.call(key)
    end
    yield
    assert_equal [blob.key], attempts
    assert ActiveStorage::Blob.unattached.exists?(blob.id)
    assert service.exist?(blob.key)
    service.define_singleton_method(:delete, original_delete)
    User.discard_profile_image(blob)
    assert_not ActiveStorage::Blob.exists?(blob.id)
    assert_not service.exist?(blob.key)
  ensure
    ActiveStorage::PurgeJob.queue_adapter = original_adapter if original_adapter
    service.define_singleton_method(:delete, original_delete) if original_delete
  end

  def assert_image_response(filename, type)
    get @image
    assert_response :success
    assert_equal type, response.media_type
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_equal File.binread(file_fixture(filename)), response.body.b
  end
end
