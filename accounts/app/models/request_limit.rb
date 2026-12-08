class RequestLimit < ApplicationRecord
  WINDOW = 15.minutes

  def self.allowed?(scope, value, maximum)
    return reserve(scope, value, maximum).present? unless block_given?

    # Hold the counter lock through authentication so parallel failures cannot
    # pass the ceiling. Return the reservation when the attempt succeeds.
    transaction do
      reservation = reserve(scope, value, maximum)
      next false unless reservation

      where(id: reservation).update_all("attempts = attempts - 1") if yield
      true
    end
  end

  # Whether the value has used up its attempts in the current window, without
  # counting this look. For a check that must not hold a lock while it runs;
  # count! then adds a failed attempt.
  def self.exhausted?(scope, value, maximum)
    where(id: key(scope, value)).where("expires_at > ? AND attempts >= ?", Time.current, maximum).exists?
  end

  # Ends the value's current window, as if it had used none of its attempts.
  def self.clear!(scope, value)
    where(id: key(scope, value)).delete_all
  end

  def self.count!(scope, value)
    reserve(scope, value, 2**31 - 1)
  end

  # Whole seconds until the value's current window ends, for Retry-After:
  # at least 1, and the whole WINDOW when no window is open.
  def self.retry_after(scope, value)
    expires_at = where(id: key(scope, value)).pick(:expires_at)
    expires_at ? [(expires_at - Time.current).ceil, 1].max : WINDOW.to_i
  end

  def self.key(scope, value)
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "#{scope}\0#{value}")
  end

  def self.reserve(scope, value, maximum)
    key = key(scope, value)
    now = Time.current
    sql = sanitize_sql_array([<<~SQL, key, now + WINDOW, now, now, now, maximum])
      INSERT INTO request_limits (id, attempts, expires_at)
      VALUES (?, 1, ?)
      ON CONFLICT (id) DO UPDATE SET
        attempts = CASE WHEN request_limits.expires_at <= ? THEN 1 ELSE request_limits.attempts + 1 END,
        expires_at = CASE WHEN request_limits.expires_at <= ? OR request_limits.attempts = 0
          THEN EXCLUDED.expires_at ELSE request_limits.expires_at END
      WHERE request_limits.expires_at <= ? OR request_limits.attempts < ?
      RETURNING id
    SQL
    connection_pool.with_connection { |db| db.exec_query(sql, "Reserve account rate limit").rows.first&.first }
  end
  private_class_method :reserve, :key
end
