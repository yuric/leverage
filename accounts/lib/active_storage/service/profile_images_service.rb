require "active_storage/service/s3_service"

# Profile images are served unchanged and never have variants. Active Storage
# still asks S3 to list and remove variants when it purges an image.
class ActiveStorage::Service::ProfileImagesService < ActiveStorage::Service::S3Service
  def delete_prefixed(_prefix)
  end
end
