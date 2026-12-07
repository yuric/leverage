# The record of each completed account deletion that outlives a restore of
# the database: one line in the service's log with the account's ID and the
# time, and no email or other personal data. The log group keeps it longer
# than the database keeps backups (infra/accounts/README.md, Backup and
# restore verification). A database restored from a point before a
# deletion brings the account back, and reapply deletes it again from those
# lines. A row in this database could not serve: the restore takes it back
# with the account.
module AccountDeletionLog
  MARKER = "ACCOUNT_DELETED".freeze
  # The whole line, after any log tags: request parameters and other values
  # someone sends are logged inside a line, never at its start.
  LINE = /\A(?:\[[^\]\n]*\] )*#{MARKER}(?:\s|\z)/
  RECORD = /\A(?:\[[^\]\n]*\] )*#{MARKER} id=(?<id>\h{8}-\h{4}-\h{4}-\h{4}-\h{12}) at=(?<at>\S+)\s*\z/

  class Malformed < StandardError; end

  # Called inside the deletion's transaction. The line is written once the
  # outermost transaction commits, so a deletion rolled back leaves none,
  # and its time is never before the commit.
  def self.record(user_id)
    User.current_transaction.after_commit do
      Rails.logger.info("#{MARKER} id=#{user_id} at=#{Time.current.utc.iso8601(6)}")
    end
  end

  # The [account ID, deletion time] of each deletion line in text. Refuses
  # all of text when one deletion line cannot be read, before anything is
  # deleted from it.
  def self.entries(text)
    text.to_s.each_line.filter_map do |line|
      next unless LINE.match?(line)

      record = RECORD.match(line)
      raise Malformed, "A logged account deletion could not be read, so nothing was deleted." unless record
      [record[:id], Time.iso8601(record[:at])]
    rescue ArgumentError
      raise Malformed, "A logged account deletion has no valid time, so nothing was deleted."
    end
  end

  # Deletes again each account text logs as deleted at or after
  # restore_point. Idempotent: an account already gone counts as absent. An
  # account created at or after restore_point is not the one the restore
  # brought back, so it is kept, whatever its address. No confirmation is
  # mailed again; the apps' teardown request is queued again, as the
  # restore lost it if it was still undelivered. Returns counts by outcome:
  # :reapplied, :absent, :kept and :before.
  def self.reapply(text, restore_point)
    entries(text).each_with_object(Hash.new(0)) do |(id, at), counts|
      counts[at < restore_point ? :before : reapply_one(id, restore_point)] += 1
    end
  end

  def self.reapply_one(id, restore_point)
    User.with_admin_access_lock do
      user = User.lock.find_by(id: id)
      next :absent unless user
      next :kept if user.created_at >= restore_point

      HostingRequest.teardown(user)
      user.destroy!
      :reapplied
    end
  end
  private_class_method :reapply_one
end
