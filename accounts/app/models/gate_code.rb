# A one-time code that lets one signed-in owner or admin into one app host
# (FR-182, HA-14; hosting-api.md, "Redeem a gate code"). Only its digest is
# kept; it is good once, for its host, for 30 seconds, and only while the
# account is still usable.
class GateCode < ApplicationRecord
  LIFETIME = 30.seconds
  ROLES = %w[owner admin].freeze

  belongs_to :user

  def self.issue(user, host, role)
    raise ArgumentError, "unknown gate role" unless ROLES.include?(role)

    code = SecureRandom.urlsafe_base64(32, false)
    create!(user: user, host: host, role: role, token_digest: Digest::SHA256.hexdigest(code), expires_at: LIFETIME.from_now)
    code
  end

  # The redeemed code's answer, or nil for any code that is unknown, used,
  # late, for another host, or of an account no longer usable. Deleting the
  # row is the redemption, so two redemptions cannot both succeed.
  def self.redeem(code, host)
    return unless code.is_a?(String) && code.match?(/\A[A-Za-z0-9_-]{43}\z/) && host.is_a?(String)

    sql = sanitize_sql_array([<<~SQL, Digest::SHA256.hexdigest(code), host, Time.current])
      DELETE FROM gate_codes WHERE token_digest = ? AND host = ? AND expires_at > ?
      RETURNING user_id, host, role
    SQL
    row = connection_pool.with_connection { |db| db.exec_query(sql, "Redeem gate code").first }
    user = row && User.find_by(id: row["user_id"])
    return unless user&.usable?
    return if row["role"] == "admin" && !user.admin?

    { "account_id" => user.hosting_account_id, "host" => row["host"], "role" => row["role"] }
  end

  def self.prune
    where("expires_at <= ?", Time.current).delete_all
  end
end
