# The record of each completed account deletion that outlives a restore of
# the database: one line in the service's log with the account's ID, the
# time and a MAC over both, and no email or other personal data. The log
# group keeps it longer than the database keeps backups
# (infra/accounts/README.md, Backup and restore verification). A database
# restored from a point before a deletion brings the account back, and
# reapply deletes it again from those lines. A row in this database could
# not serve: the restore takes it back with the account.
module AccountDeletionLog
  MARKER = "ACCOUNT_DELETED".freeze
  # The time as record writes it: UTC, to the microsecond.
  TIME = /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z/
  # The whole line, after any log tags. Only a line that starts with the
  # marker is a deletion line; only one whose MAC verifies is applied.
  LINE = /\A(?:\[[^\]\n]*\] )*#{MARKER}(?:\s|\z)/
  RECORD = /\A(?:\[[^\]\n]*\] )*#{MARKER} id=(?<id>\h{8}-\h{4}-\h{4}-\h{4}-\h{12}) at=(?<at>#{TIME}) mac=(?<mac>\h{64})\s*\z/
  # Lines from this long before the restore point are applied too, for
  # clock skew between the service and the database. An account the
  # restored database no longer holds counts as absent.
  SKEW = 1.minute
  PURPOSE = "account deletion log".freeze

  # Called inside the deletion's transaction. The line is written once the
  # outermost transaction commits, so a deletion rolled back leaves none,
  # and its time is never before the commit.
  def self.record(user_id)
    User.current_transaction.after_commit do
      Rails.logger.info(line(user_id, Time.current.utc.iso8601(6)))
    end
  end

  def self.line(id, at) = "#{MARKER} id=#{id} at=#{at} mac=#{mac(id, at)}"

  # Keyed by a key derived from secret_key_base for this purpose alone.
  def self.mac(id, at)
    key = Rails.application.key_generator.generate_key(PURPOSE, 32)
    OpenSSL::HMAC.hexdigest("SHA256", key, "#{id}\0#{at}")
  end

  # The [account ID, deletion time] of each deletion line in text that this
  # service wrote, with a time no later than now, and the number of
  # deletion lines skipped because they did not verify or could not be
  # read. Lines that do not start with the marker are not counted.
  def self.entries(text, now: Time.current)
    skipped = 0
    entries = text.to_s.each_line.filter_map do |line|
      next unless LINE.match?(line)

      entry = verified(line, now)
      skipped += 1 unless entry
      entry
    end
    [entries, skipped]
  end

  def self.verified(line, now)
    record = RECORD.match(line)
    return unless record && ActiveSupport::SecurityUtils.secure_compare(mac(record[:id], record[:at]), record[:mac])

    at = Time.iso8601(record[:at])
    [record[:id], at] unless at > now
  rescue ArgumentError
    nil
  end
  private_class_method :verified

  # Deletes again each account text logs as deleted at or after a minute
  # before restore_point. Idempotent: an account already gone counts as
  # absent. An account created at or after restore_point is not the one the
  # restore brought back, so it is kept, whatever its address. No
  # confirmation is mailed again; the apps' teardown request is queued
  # again, as the restore lost it if it was still undelivered. Returns
  # counts by outcome: :reapplied, :absent, :kept, :before and :skipped.
  def self.reapply(text, restore_point, now: Time.current)
    entries, skipped = entries(text, now: now)
    counts = %i[reapplied absent kept before].index_with(0).merge(skipped: skipped)
    entries.each do |id, at|
      counts[at < restore_point - SKEW ? :before : reapply_one(id, restore_point)] += 1
    end
    counts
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
