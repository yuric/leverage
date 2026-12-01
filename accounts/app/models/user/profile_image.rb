require "stringio"
require "zlib"

module User::ProfileImage
  extend ActiveSupport::Concern

  REJECTED = "Use a PNG or JPEG up to 5 MB.".freeze
  EXTENSIONS = { "image/png" => "png", "image/jpeg" => "jpg" }.freeze
  CONTENT_TYPES = EXTENSIONS.keys.freeze
  MAX_BYTES = 5.megabytes
  JPEG_FRAME_MARKERS = [0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf].freeze

  class Unavailable < StandardError; end

  included do
    has_one_attached :image, dependent: :detach
    before_save :discard_previous_image_after_commit, if: -> { attachment_changes.key?("image") }
    before_destroy :discard_previous_image_after_commit, prepend: true
  end

  class_methods do
    # Upload before changing the profile. A failed storage write then leaves
    # the old attachment and the other profile fields intact.
    def prepare_profile_image(upload)
      return unless upload.is_a?(ActionDispatch::Http::UploadedFile)
      return unless upload.size.between?(1, MAX_BYTES)

      upload.rewind
      bytes = upload.read(MAX_BYTES + 1)
      return unless bytes && bytes.bytesize <= MAX_BYTES

      if Rails.configuration.active_storage.service == :unconfigured
        raise Unavailable
      end

      io = StringIO.new(bytes)
      blob = ActiveStorage::Blob.build_after_unfurling(io: io, filename: "profile")
      return unless profile_image_complete?(blob.content_type, bytes)

      blob.filename = "profile.#{EXTENSIONS.fetch(blob.content_type)}"
      blob.save!
      io.rewind
      blob.upload_without_unfurling(io)
      blob
    rescue ActiveStorage::Error, Aws::S3::Errors::ServiceError, Seahorse::Client::NetworkingError, SystemCallError, IOError => error
      discard_profile_image(blob)
      Rails.logger.warn("Profile image upload failed (#{error.class.name})")
      raise Unavailable
    end

    # A profile validation failure or canceled transaction leaves the staged
    # blob unattached. The blob foreign key also protects committed images.
    def discard_profile_image(blob)
      return unless blob&.persisted?

      # Keep the key for retry if storage is unavailable. Lock the row so
      # the attachment foreign key also serializes concurrent reattachment.
      ActiveStorage::Blob.transaction(requires_new: true) do
        stored = ActiveStorage::Blob.lock.find_by(id: blob.id)
        next unless stored && !stored.attachments.exists?

        stored.destroy!
        begin
          stored.delete
        rescue StandardError => error
          Rails.logger.warn("Profile image cleanup failed (#{error.class.name})")
          raise ActiveRecord::Rollback
        end
      end
    end

    private

    def profile_image_complete?(content_type, bytes)
      case content_type
      when "image/png" then complete_png?(bytes)
      when "image/jpeg" then complete_jpeg?(bytes)
      else false
      end
    end

    def complete_png?(bytes)
      # Each chunk must fit, have a matching checksum and end exactly at IEND.
      first_chunk = true
      has_image_data = false
      offset = 8 # PNG signature
      while offset + 12 <= bytes.bytesize
        length, type = bytes.unpack("Na4", offset: offset)
        return false if offset + length + 12 > bytes.bytesize
        return false if first_chunk && (type != "IHDR" || length != 13)

        chunk = bytes.byteslice(offset + 4, length + 4)
        checksum = bytes.unpack1("N", offset: offset + length + 8)
        return false unless Zlib.crc32(chunk) == checksum

        offset += length + 12
        return length.zero? && has_image_data && offset == bytes.bytesize if type == "IEND"

        has_image_data ||= type == "IDAT" && length.positive?
        first_chunk = false
      end
      false
    end

    def complete_jpeg?(bytes)
      return false unless bytes.end_with?("\xFF\xD9".b)

      # Follow segment lengths up to the first scan, so bytes in a metadata
      # segment cannot stand in for a frame or scan marker.
      offset = 2 # JPEG start of image
      has_frame = false
      while offset + 4 < bytes.bytesize
        return false unless bytes.getbyte(offset) == 0xff

        offset += 1 while bytes.getbyte(offset) == 0xff
        marker = bytes.getbyte(offset)
        return false if marker.nil? || offset + 3 > bytes.bytesize

        length = bytes.unpack1("n", offset: offset + 1)
        return false if length < 2 || offset + 1 + length > bytes.bytesize

        offset += 1 + length
        return has_frame && length >= 6 && offset < bytes.bytesize - 2 if marker == 0xda

        has_frame ||= JPEG_FRAME_MARKERS.include?(marker) && length >= 8
      end
      false
    end
  end

  private def discard_previous_image_after_commit
    previous = image_attachment&.blob
    if previous
      User.current_transaction.after_commit { User.discard_profile_image(previous) }
    end
  end

  def remove_profile_image
    self.image = nil
  end
end
