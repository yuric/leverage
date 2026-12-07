require "test_helper"
require "rake"

# Each completed deletion writes one log line with the account's ID and the
# time, and the operator's task deletes again, from those lines, an account
# that a database restored from before its deletion brought back.
class AccountDeletionLogTest < ActiveSupport::TestCase
  EMAIL = "leaving@example.test".freeze
  PASSWORD = "a long example passphrase".freeze

  setup do
    @user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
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
    User.delete_now(user, by_admin: by_admin, listed: true) { true }
  end

  def line(id, at) = "ACCOUNT_DELETED id=#{id} at=#{at.utc.iso8601(6)}"

  test "a completed deletion logs the account's ID and the time, and no email" do
    id = @user.id
    log = capture_log { assert_equal :deleted, delete(@user) }
    entries = AccountDeletionLog.entries(log)
    assert_equal [id], entries.map(&:first)
    assert_in_delta Time.current, entries.sole.last, 5
    refute_includes log, EMAIL
    refute_includes log, PASSWORD
  end

  test "an admin's deletion logs the same line" do
    id = @user.id
    log = capture_log { assert_equal :deleted, delete(@user, by_admin: true) }
    assert_equal [id], AccountDeletionLog.entries(log).map(&:first)
  end

  test "a refused or rolled-back deletion logs nothing" do
    log = capture_log do
      assert_equal :no, User.delete_now(@user, listed: true) { :no }
      User.transaction(requires_new: true) do
        assert_equal :deleted, delete(@user)
        raise ActiveRecord::Rollback
      end
    end
    assert User.exists?(@user.id)
    assert_empty AccountDeletionLog.entries(log)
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

  test "a deletion logged before the restore point is left alone" do
    restore_point = Time.current
    counts = AccountDeletionLog.reapply(line(@user.id, restore_point - 1), restore_point)
    assert_equal 1, counts[:before]
    assert User.exists?(@user.id)
  end

  # Request parameters are logged inside a line, never at its start, so a
  # value someone sends cannot pass for a deletion.
  test "a deletion line quoted inside another line is ignored" do
    restore_point = 1.minute.ago
    forged = %(  Parameters: {"note" => "#{line(@user.id, Time.current)}"})
    assert_empty AccountDeletionLog.entries(forged)
    assert_equal 0, AccountDeletionLog.reapply(forged, restore_point)[:reapplied]
    assert User.exists?(@user.id)
  end

  test "a malformed deletion line refuses the whole run" do
    restore_point = 1.minute.ago
    lines = "#{line(@user.id, Time.current)}\nACCOUNT_DELETED id=#{@user.id} at=yesterday\n"
    assert_raises(AccountDeletionLog::Malformed) { AccountDeletionLog.reapply(lines, restore_point) }
    assert User.exists?(@user.id)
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
    refute User.exists?(@user.id)
    refute_includes output, @user.id
  ensure
    %w[RESTORE_POINT DELETIONS].each { |name| saved.key?(name) ? ENV[name] = saved[name] : ENV.delete(name) }
  end
end
