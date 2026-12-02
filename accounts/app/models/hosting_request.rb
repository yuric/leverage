# Lock, Unlock and account deletion as the hosting service must learn them
# (FR-184, FR-185; hosting-api.md, "Set an account's state" and "Tear an
# account down"). Each is written in the transaction of its change and
# delivered by the worker, as mail requests are, until the hosting service
# confirms it. account_id is the hosted account ID; no foreign key, so a
# teardown outlives its account.
class HostingRequest < ApplicationRecord
  # Called under the account's row lock. The version grows with each change
  # of the account's state, so a late retry of an older Lock or Unlock never
  # undoes a newer one; a newer state replaces an undelivered older one.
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

  # Every answer but the confirmation is retried with backoff: dropping a
  # Lock or a teardown would leave apps open that must not be.
  def deliver(admin)
    confirmed = if kind == "state"
      admin.set_state(account_id, state, version)
    else
      admin.teardown(account_id)
    end
    return destroy! if confirmed

    retry_later("answer")
  rescue Hosting::Unavailable => error
    retry_later(error.class.name)
  end

  private

  def retry_later(reason)
    Rails.logger.warn("Hosting #{kind} delivery not confirmed (#{reason}); retry scheduled")
    update!(attempts: attempts + 1, available_at: [2**[attempts, 10].min, 900].min.seconds.from_now)
  end
end
