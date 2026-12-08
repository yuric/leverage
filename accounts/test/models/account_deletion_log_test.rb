require "test_helper"
require "rake"

# Each completed deletion writes one log line with the account's ID and the
# time, and the operator's task deletes again, from those lines, an account
# that a database restored from before its deletion brought back.
class AccountDeletionLogTest < ActiveSupport::TestCase
  EMAIL = "leaving@example.test".freeze
  PASSWORD = "a long example passphrase".freeze

  setup do
    # Created well before any restore point below, unless a test says otherwise.
    @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current, created_at: 1.hour.ago)
  end

  # Production logs at info, as config/environments/production.rb sets.
  def capture_log
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io, level: :info)
    Rails.logger.broadcast_to(logger)
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  def delete(user, by_admin: false)
    User.delete_now(user, by_admin: by_admin, listed_snapshot: []) { true }
  end

  def line(id, at) = AccountDeletionLog.line(id, at.utc.iso8601(6))

  def entries(text, **) = AccountDeletionLog.entries(text, **).first

  test "a completed deletion logs the account's ID and the time, and no email" do
    id = @user.id
    log = capture_log { assert_equal :deleted, delete(@user) }
    entries = entries(log)
    assert_equal [id], entries.map(&:first)
    assert_in_delta Time.current, entries.sole.last, 5
    refute_includes log, EMAIL
    refute_includes log, PASSWORD
  end

  test "an admin's deletion logs the same line" do
    id = @user.id
    log = capture_log { assert_equal :deleted, delete(@user, by_admin: true) }
    assert_equal [id], entries(log).map(&:first)
  end

  test "a refused or rolled-back deletion logs nothing" do
    log = capture_log do
      assert_equal :no, User.delete_now(@user, listed_snapshot: []) { :no }
      User.transaction(requires_new: true) do
        assert_equal :deleted, delete(@user)
        raise ActiveRecord::Rollback
      end
    end
    assert User.exists?(@user.id)
    assert_empty entries(log)
  end

  test "re-applying deletes a restored account again, once, without a second notice" do
    restore_point = 1.minute.from_now
    lines = "[request] #{line(@user.id, restore_point + 1)}\nunrelated line\n"
    travel 2.minutes do
      counts = AccountDeletionLog.reapply(lines, restore_point)
      assert_equal 1, counts[:reapplied]
      refute User.exists?(@user.id)
      assert HostingRequest.exists?(account_id: @user.id, kind: "teardown")
      assert_empty AccountDeletionNotice.all

      again = AccountDeletionLog.reapply(lines, restore_point)
      assert_equal 0, again[:reapplied]
      assert_equal 1, again[:absent]
    end
  end

  test "an account created after the restore point under the same email is never deleted" do
    restore_point = 1.minute.from_now
    deleted_id = @user.id
    lines = line(deleted_id, restore_point + 1)
    travel 2.minutes do
      assert_equal 1, AccountDeletionLog.reapply(lines, restore_point)[:reapplied]
      newcomer = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
      counts = AccountDeletionLog.reapply("#{lines}\n#{line(newcomer.id, restore_point + 30)}", restore_point)
      assert_equal 0, counts[:reapplied]
      assert_equal 1, counts[:kept]
      assert User.exists?(newcomer.id)
    end
  end

  test "a deletion logged over a minute before the restore point is left alone" do
    restore_point = Time.current
    counts = AccountDeletionLog.reapply(line(@user.id, restore_point - 61), restore_point)
    assert_equal 1, counts[:before]
    assert User.exists?(@user.id)
  end

  test "a deletion line quoted inside another line is ignored" do
    restore_point = 1.minute.ago
    quoted = %(  Parameters: {"note" => "#{line(@user.id, Time.current)}"})
    assert_empty entries(quoted)
    assert_equal 0, AccountDeletionLog.reapply(quoted, restore_point)[:reapplied]
    assert User.exists?(@user.id)
  end

  test "a deletion line without a valid MAC is skipped and counted" do
    restore_point = 1.minute.ago
    at = Time.current.utc.iso8601(6)
    unsigned = "ACCOUNT_DELETED id=#{@user.id} at=#{at}"
    wrong_key = "#{unsigned} mac=#{OpenSSL::HMAC.hexdigest('SHA256', 'another key', "#{@user.id}\0#{at}")}"
    counts = AccountDeletionLog.reapply("#{unsigned}\n#{wrong_key}\n", restore_point)
    assert_equal 0, counts[:reapplied]
    assert_equal 2, counts[:skipped]
    assert User.exists?(@user.id)
  end

  test "a line whose ID or time was changed after signing is skipped" do
    restore_point = 1.minute.ago
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current,
                         created_at: 1.hour.ago)
    signed = line(other.id, Time.current)
    changed_id = signed.sub(other.id, @user.id)
    changed_at = signed.sub(/at=\S+/, "at=#{(Time.current - 1).utc.iso8601(6)}")
    counts = AccountDeletionLog.reapply("#{changed_id}\n#{changed_at}\n", restore_point)
    assert_equal({ reapplied: 0, skipped: 2 }, counts.slice(:reapplied, :skipped))
    assert User.exists?(@user.id)
    assert User.exists?(other.id)
  end

  test "a line with a time later than the run is skipped" do
    restore_point = 1.minute.ago
    counts = AccountDeletionLog.reapply(line(@user.id, 1.minute.from_now), restore_point)
    assert_equal({ reapplied: 0, skipped: 1 }, counts.slice(:reapplied, :skipped))
    assert User.exists?(@user.id)
  end

  test "an unreadable or unknown line is skipped and counted, and the verified lines still apply" do
    restore_point = 1.minute.ago
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current,
                         created_at: 1.hour.ago)
    now = Time.current.utc.iso8601(6)
    unknown = SecureRandom.uuid
    lines = [
      "ACCOUNT_DELETED id=#{@user.id} at=yesterday",
      AccountDeletionLog.line("not-an-id", now),
      "ACCOUNT_DELETED id=#{@user.id} at=#{now} mac=#{AccountDeletionLog.mac(@user.id, now)} more",
      line(other.id, Time.current),
      line(unknown, Time.current)
    ].join("\n")
    counts = AccountDeletionLog.reapply(lines, restore_point)
    assert_equal({ reapplied: 1, absent: 1, skipped: 3 }, counts.slice(:reapplied, :absent, :skipped))
    assert User.exists?(@user.id)
    refute User.exists?(other.id)
  end

  test "a deletion logged up to a minute before the restore point is applied, and none earlier" do
    restore_point = Time.current.change(usec: 0)
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current,
                         created_at: 1.hour.ago)
    @user.update_columns(created_at: restore_point - 1.hour)
    other.update_columns(created_at: restore_point - 1.hour)
    edge = restore_point - AccountDeletionLog::SKEW
    counts = AccountDeletionLog.reapply("#{line(@user.id, edge)}\n#{line(other.id, edge - 0.000001)}", restore_point)
    assert_equal({ reapplied: 1, before: 1 }, counts.slice(:reapplied, :before))
    refute User.exists?(@user.id)
    assert User.exists?(other.id)
  end

  test "an account created just before the restore point is deleted, and one created at it is kept" do
    restore_point = Time.current.change(usec: 0)
    other = User.create!(email_address: "other@example.test", password: PASSWORD, verified_at: Time.current,
                         created_at: 1.hour.ago)
    @user.update_columns(created_at: restore_point - 0.000001)
    other.update_columns(created_at: restore_point)
    counts = AccountDeletionLog.reapply("#{line(@user.id, restore_point)}\n#{line(other.id, restore_point)}", restore_point)
    assert_equal({ reapplied: 1, kept: 1 }, counts.slice(:reapplied, :kept))
    refute User.exists?(@user.id)
    assert User.exists?(other.id)
  end

  test "the operator task needs a restore point and reports its counts" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:reapply_deletions")
    saved = ENV.to_h.slice("RESTORE_POINT", "DELETIONS")
    ENV["DELETIONS"] = line(@user.id, Time.current)
    ENV.delete("RESTORE_POINT")
    error = assert_raises(SystemExit) { Rake::Task["accounts:reapply_deletions"].execute }
    refute_equal 0, error.status
    assert User.exists?(@user.id)

    restore_point = 1.minute.from_now.change(usec: 0)
    ENV["RESTORE_POINT"] = restore_point.utc.iso8601
    ENV["DELETIONS"] = line(@user.id, restore_point + 1)
    output, = travel(2.minutes) { capture_io { Rake::Task["accounts:reapply_deletions"].execute } }
    assert_match(/re-applied: 1\b/, output)
    assert_match(/Skipped, not verified or later than now: 0\b/, output)
    refute User.exists?(@user.id)
    refute_includes output, @user.id
  ensure
    %w[RESTORE_POINT DELETIONS].each { |name| saved.key?(name) ? ENV[name] = saved[name] : ENV.delete(name) }
  end
end
