class AccessRequest < ApplicationRecord
  # A read is one app command per saved response (FR-138).
  def self.response_read_key(response_id) = "access-read-#{response_id}"
end
