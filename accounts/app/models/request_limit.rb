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

  def self.count!(scope, value)
    reserve(scope, value, 2**31 - 1)
  end

  # An allowance that slows down instead of shutting. The first `free`
  # attempts go ahead at once; after that each attempt waits 1, 2, 4 ...
  # seconds, at most `longest`, from the one before. Each attempt that goes
  # ahead is counted before it runs and starts the WINDOW again, so the
  # count ends after a quiet WINDOW, or when forget clears it after a
  # success. A refused attempt changes nothing, so refusals never lengthen
  # the wait. Returns nil when the attempt may go ahead, else the whole
  # seconds to wait. The row lock is held to the end of the caller's
  # transaction, if there is one.
  def self.backoff(scope, value, free, longest)
    id = key(scope, value)
    transaction do
      now = Time.current
      insert_all([{ id: id, attempts: 0, expires_at: now + WINDOW }])
      row = lock.find(id)
      row.assign_attributes(attempts: 0, available_at: nil) if row.expires_at <= now
      next (row.available_at - now).ceil if row.available_at && row.available_at > now

      row.attempts += 1
      row.available_at = (now + [2**[row.attempts - free, 16].min, longest].min if row.attempts >= free)
      row.update!(expires_at: now + WINDOW)
      nil
    end
  end

  def self.forget(scope, value)
    where(id: key(scope, value)).delete_all
  end

  # Marks the value for `duration`, for remembered?.
  def self.remember(scope, value, duration)
    upsert({ id: key(scope, value), attempts: 0, expires_at: Time.current + duration })
  end

  def self.remembered?(scope, value)
    where(id: key(scope, value)).where("expires_at > ?", Time.current).exists?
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
