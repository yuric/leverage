# The signatures of identity headers the account service has accepted, kept
# for the header's freshness window, so a captured header is good for one
# call (hosting-api.md, "The identity header").
class HostingCallNonce < ApplicationRecord
  # True when this signature was not used before. Only a digest is kept.
  def self.claim!(signature, expires_at)
    insert_all([{ id: key(signature), expires_at: expires_at }], unique_by: :id).rows.any?
  end

  # A quick refusal before STS is asked; claim! still decides.
  def self.used?(signature)
    exists?(id: key(signature))
  end

  def self.key(signature) = OpenSSL::Digest::SHA256.hexdigest(signature)
  private_class_method :key

  def self.prune
    where("expires_at <= ?", Time.current).delete_all
  end
end
