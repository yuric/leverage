class RequestLimit < ApplicationRecord
  WINDOW = 15.minutes

  # PostgreSQL increments a shared counter atomically across workers and hosts.
  def self.allowed?(scope, value, maximum)
    key = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "#{scope}\0#{value}")
    now = Time.current
    sql = sanitize_sql_array([<<~SQL, key, now + WINDOW, now, now])
      INSERT INTO request_limits (id, attempts, expires_at)
      VALUES (?, 1, ?)
      ON CONFLICT (id) DO UPDATE SET
        attempts = CASE WHEN request_limits.expires_at <= ? THEN 1 ELSE request_limits.attempts + 1 END,
        expires_at = CASE WHEN request_limits.expires_at <= ? THEN EXCLUDED.expires_at ELSE request_limits.expires_at END
      RETURNING attempts
    SQL
    connection_pool.with_connection { |db| db.exec_query(sql, "Increment account rate limit").rows.first.first <= maximum }
  end
end
