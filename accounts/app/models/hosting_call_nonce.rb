# The signed nonces of identity headers the account service has accepted,
# kept for the header's freshness window, so a captured header is good for
# one call while two identical calls in the same second, each with its own
# nonce, both pass (hosting-api.md, "The identity header").
class HostingCallNonce < ApplicationRecord
  # True when this nonce was not used before. Only a digest is kept.
  def self.claim!(nonce, expires_at)
    insert_all([{ id: key(nonce), expires_at: expires_at }], unique_by: :id).rows.any?
  end

  # A quick refusal before STS is asked; claim! still decides.
  def self.used?(nonce)
    exists?(id: key(nonce))
  end

  def self.key(nonce) = OpenSSL::Digest::SHA256.hexdigest(nonce)
  private_class_method :key

  def self.prune
    where("expires_at <= ?", Time.current).delete_all
  end
end
