# The production worker and release tasks can boot without a bucket.
# The base service rejects storage operations.
class ActiveStorage::Service::UnconfiguredService < ActiveStorage::Service
end
