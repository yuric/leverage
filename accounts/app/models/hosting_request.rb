# Lock, Unlock and account deletion as the hosting service must learn them
# (FR-184, FR-185; hosting-api.md, "Set an account's state" and "Tear an
# account down"). Each is written in the transaction of its change and
# delivered by the worker, as mail requests are, until the hosting service
# confirms it. account_id is the hosted account ID; no foreign key, so a
# teardown outlives its account.
class HostingRequest < ApplicationRecord
  # The line report_backlog writes, which the metric filter in
  # infra/accounts/service.yaml turns into the alarmed metric.
  BACKLOG_METRIC = "hosting_request_oldest_seconds".freeze

  # Called under the account's row lock. The version grows with each change
  # of the account's state, so a late retry of an older Lock or Unlock never
  # undoes a newer one; a newer state replaces an undelivered older one,
  # except that an Unlock never replaces an undelivered Lock: the hosting
  # service turns Share off only on an applied disabled (FR-098), so the
  # Lock goes first and its confirmation queues the Unlock (deliver).
  def self.set_state(user, state)
    version = [(Time.current.to_r * 1000).floor, user.hosting_state_version + 1].max
    user.update_columns(hosting_state_version: version)
    now = Time.current
    sql = sanitize_sql_array([<<~SQL, user.hosting_account_id, state, version, now])
      INSERT INTO hosting_requests (account_id, kind, state, version, available_at, attempts)
      VALUES (?, 'state', ?, ?, ?, 0)
      ON CONFLICT (account_id, kind) DO UPDATE SET
        state = EXCLUDED.state, version = EXCLUDED.version, available_at = EXCLUDED.available_at, attempts = 0
      WHERE hosting_requests.version < EXCLUDED.version
        AND NOT (hosting_requests.state = 'disabled' AND EXCLUDED.state = 'active')
    SQL
    connection_pool.with_connection { |db| db.exec_update(sql, "Queue hosting account state") }
  end

  # Called in the deletion's transaction. No state follows a teardown.
  def self.teardown(user)
    where(account_id: user.hosting_account_id, kind: "state").delete_all
    insert_all([{ account_id: user.hosting_account_id, kind: "teardown", available_at: Time.current }], unique_by: %i[account_id kind])
  end

  def self.deliver_next
    admin = Hosting::Admin.client
    return false unless admin

    transaction do
      request = where("available_at <= ?", Time.current).order(:available_at, :id).lock("FOR UPDATE SKIP LOCKED").first
      next false unless request

      request.deliver(admin)
      true
    end
  end

  # The wait before the retry that follows attempts failed deliveries.
  def self.backoff(attempts) = [2**[attempts, 10].min, 900].min

  # Writes one JSON line with how long the oldest undelivered request has
  # waited, in whole seconds, and how many wait; the worker calls it once a
  # minute. A request's wait is counted from its retry schedule: the waits
  # its failed attempts set plus the time since it fell due. That is never
  # more than its real age, and equal to it while the worker takes each
  # retry as it falls due, which it does within a second.
  def self.report_backlog(io = $stdout)
    now = Time.current
    waits = pluck(:attempts, :available_at).map do |attempts, available_at|
      attempts.times.sum { |attempt| backoff(attempt) } + (now - available_at)
    end
    io.puts(JSON.generate({ metric: BACKLOG_METRIC, value: [waits.max.to_f, 0].max.round, pending: waits.size }))
    io.flush
  end

  # Every answer but the confirmation is retried with backoff: dropping a
  # Lock or a teardown would leave apps open that must not be.
  def deliver(admin)
    confirmed = if kind == "state"
      admin.set_state(account_id, state, version)
    else
      admin.teardown(account_id)
    end
    return retry_later("answer") unless confirmed
    return if unlock_waiting

    destroy!
  rescue Hosting::Unavailable => error
    retry_later(error.class.name)
  end

  private

  # After a confirmed Lock: an Unlock that came while it waited kept it
  # (set_state), so the account's newer active state is sent next, with the
  # Unlock's version. The account's row is read in this transaction; an
  # Unlock still running waits on this request's row lock and, once the row
  # is gone, inserts its own request.
  def unlock_waiting
    return false unless kind == "state" && state == "disabled"

    user = User.find_by(id: account_id)
    return false unless user && !user.disabled_at? && user.hosting_state_version > version

    update!(state: "active", version: user.hosting_state_version, attempts: 0, available_at: Time.current)
  end

  def retry_later(reason)
    Rails.logger.warn("Hosting #{kind} delivery not confirmed (#{reason}); retry scheduled")
    update!(attempts: attempts + 1, available_at: self.class.backoff(attempts).seconds.from_now)
  end
end
