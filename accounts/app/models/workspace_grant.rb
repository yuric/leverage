class WorkspaceGrant < ApplicationRecord
  belongs_to :user_session
  LIFETIME = 60.seconds
  FORMAT = /\Alwg_[A-Za-z0-9_-]{43}\z/

  def self.issue(native_token)
    session = UserSession.lookup(native_token, "native")
    return unless session
    grant = "lwg_#{SecureRandom.urlsafe_base64(32, false)}"
    create!(user_session: session, token_digest: Digest::SHA256.hexdigest(grant), expires_at: LIFETIME.from_now)
    grant
  rescue ActiveRecord::InvalidForeignKey
    # Concurrent sign-out removed the parent session between lookup and insert.
    nil
  end

  def self.redeem(grant)
    return unless grant.is_a?(String) && FORMAT.match?(grant)
    # DELETE RETURNING elects one winner even for simultaneous redemptions.
    # Check the underlying account and session in the very same statement.
    now = Time.current
    sql = sanitize_sql_array([<<~SQL, Digest::SHA256.hexdigest(grant), now, now])
      DELETE FROM workspace_grants AS g USING user_sessions AS s, users AS u
      WHERE g.token_digest = ? AND g.expires_at > ?
        AND s.id = g.user_session_id AND s.kind = 'native' AND s.expires_at > ?
        AND u.id = s.user_id AND u.disabled_at IS NULL AND u.verified_at IS NOT NULL
      RETURNING u.id, u.email_address, TRUE AS email_verified
    SQL
    connection_pool.with_connection { |db| db.exec_query(sql, "Redeem workspace grant").first }
  end
end
