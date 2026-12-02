require "test_helper"
require "active_job/test_helper"

class ProfileImageTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @user = User.create!(email_address: "profile@example.test", password: "example password")
  end

  test "profile images accept PNG and JPEG from their bytes" do
    %w[profile.png profile.jpg].zip(%w[image/png image/jpeg]).each do |filename, content_type|
      blob = prepared_image(fixture_bytes(filename))
      assert_equal content_type, blob.content_type
      assert_equal fixture_bytes(filename), blob.download
      User.discard_profile_image(blob)
      assert_not blob.service.exist?(blob.key)
    end
  end

  test "profile image rejects spoofed, truncated, and oversized files and keeps the old attachment" do
    old = attach_image("profile.png")
    png = fixture_bytes("profile.png")
    jpeg = fixture_bytes("profile.jpg")
    ["<svg xmlns='http://www.w3.org/2000/svg'/>", png.byteslice(0, 32),
      jpeg.byteslice(0, jpeg.bytesize - 2), "\xFF\xD8\xFF\xE0\xFF\xD9".b, png + "x" * 5.megabytes].each do |bytes|
      assert_nil prepared_image(bytes)
      assert_equal old.id, @user.reload.image.blob.id
      assert old.service.exist?(old.key)
    end
  end

  test "a storage upload error keeps the old attachment and discards the staged blob" do
    old = attach_image("profile.png")
    service = old.service
    upload = service.method(:upload)
    service.define_singleton_method(:upload) { |*| raise ActiveStorage::IntegrityError }

    assert_no_difference("ActiveStorage::Blob.count") do
      assert_raises(User::ProfileImage::Unavailable) { prepared_image(fixture_bytes("profile.jpg")) }
    end
    assert_equal old.id, @user.reload.image.blob.id
    assert service.exist?(old.key)
  ensure
    service.define_singleton_method(:upload, upload) if upload
  end

  test "cleanup failure inside another transaction preserves the staged blob and commits unrelated work" do
    blob = prepared_image(fixture_bytes("profile.png"))
    service = blob.service
    original_delete = service.method(:delete)
    service.define_singleton_method(:delete) { |_| raise Aws::Errors::MissingCredentialsError }

    User.transaction do
      User.discard_profile_image(blob)
      @user.update!(first_name: "Changed")
    end

    assert_equal "Changed", @user.reload.first_name
    assert ActiveStorage::Blob.unattached.exists?(blob.id)
    assert_equal fixture_bytes("profile.png"), blob.download
  ensure
    service.define_singleton_method(:delete, original_delete) if original_delete
    User.discard_profile_image(blob) if blob
  end

  test "replacing and clearing a profile image purge the old stored file" do
    old = attach_image("profile.png")
    current = perform_enqueued_jobs { attach_image("profile.jpg") }
    assert_not old.service.exist?(old.key)
    assert_equal current.id, @user.reload.image.blob.id
    assert current.service.exist?(current.key)

    perform_enqueued_jobs do
      @user.remove_profile_image
      @user.save!
    end
    assert_not @user.reload.image.attached?
    assert_not current.service.exist?(current.key)
  end

  test "rolling back a profile edit retains the old file and lets the caller discard its upload" do
    old = attach_image("profile.png")
    staged = prepared_image(fixture_bytes("profile.jpg"))
    @user.with_lock do
      @user.image = staged
      @user.save!
      raise ActiveRecord::Rollback
    end
    User.discard_profile_image(staged)

    assert_equal old.id, @user.reload.image.blob.id
    assert old.service.exist?(old.key)
    assert_not staged.service.exist?(staged.key)
  end

  test "rolling back a clear or an account deletion leaves the image attached and readable" do
    old = attach_image("profile.png")
    @user.with_lock do
      @user.remove_profile_image
      @user.save!
      raise ActiveRecord::Rollback
    end
    assert_equal old.id, @user.reload.image.blob.id
    assert_equal fixture_bytes("profile.png"), old.download

    @user.with_lock do
      @user.destroy!
      raise ActiveRecord::Rollback
    end
    assert_equal old.id, @user.reload.image.blob.id
    assert_equal fixture_bytes("profile.png"), old.download
  end

  test "destroying an account purges its stored profile image" do
    blob = attach_image("profile.png")
    perform_enqueued_jobs { @user.destroy! }

    assert_not ActiveStorage::Blob.exists?(blob.id)
    assert_not blob.service.exist?(blob.key)
  end

  test "S3 image purge deletes the object without listing the bucket" do
    service = ActiveStorage::Service.configure(:profile_images, {
      profile_images: {
        service: "ProfileImages", bucket: "profiles-example", region: "us-east-1", stub_responses: true
      }
    })
    blob = prepared_image(fixture_bytes("profile.png"))
    blob.define_singleton_method(:service) { service }

    blob.purge

    assert_not ActiveStorage::Blob.exists?(blob.id)
    requests = service.client.client.api_requests
    assert_equal [:delete_object], requests.map { |req| req[:operation_name] }
    assert_equal "profiles-example", requests.sole[:params][:bucket]
    assert_equal blob.key, requests.sole[:params][:key]
  end

  private

  def attach_image(filename)
    blob = prepared_image(fixture_bytes(filename))
    @user.image = blob
    @user.save!
    User.discard_profile_image(blob)
    blob
  end

  def fixture_bytes(filename)
    File.binread(Rails.root.join("test/fixtures/files", filename))
  end

  def prepared_image(bytes)
    Tempfile.create(binmode: true) do |file|
      file.write(bytes)
      file.rewind
      upload = ActionDispatch::Http::UploadedFile.new(tempfile: file, filename: "supplied.gif", type: "image/gif")
      User.prepare_profile_image(upload)
    end
  end
end
