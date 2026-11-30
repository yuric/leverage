require "test_helper"
require_relative "rows"
require_relative "../../db/migrate/20261130000300_limit_hosted_adoption_by_workspace"

class HostedAdoptionMigrationTest < ActiveSupport::TestCase
  include DbRows

  test "the workspace ceiling applies to legacy proofs without erasing their account history" do
    # Recreate the earlier table shape inside this test's DDL transaction.
    db.execute <<~SQL
      DELETE FROM hosted_adoption_attempts WHERE hosted_account_id IS NULL;
      DROP INDEX index_hosted_adoption_overflow_on_workspace;
      ALTER TABLE hosted_adoption_attempts DROP COLUMN overflow, ALTER COLUMN hosted_account_id SET NOT NULL;
    SQL

    first_workspace = workspace
    second_workspace = insert("workspaces", {})
    old_workspace = insert("workspaces", {})
    now = db.select_value("SELECT clock_timestamp()")
    timestamp = now - 10.seconds

    accounts = Array.new(12) { SecureRandom.uuid }.sort
    accounts.reverse_each { |account| add_attempt(first_workspace, account, timestamp, failures: 14) }
    second = SecureRandom.uuid
    add_attempt(second_workspace, second, now + 1.hour)
    11.times { add_attempt(old_workspace, SecureRandom.uuid, now - 25.hours) }

    change = LimitHostedAdoptionByWorkspace.new
    change.verbose = false
    change.migrate(:up)

    rows = attempts(first_workspace)
    assert_equal accounts.first(10), rows.select { |row| !row.fetch("overflow") }.pluck("hosted_account_id")
    assert_equal accounts.last(2), rows.select { |row| row.fetch("overflow") && row["hosted_account_id"] }.pluck("hosted_account_id")
    assert_equal [ 14 ], rows.select { |row| row["hosted_account_id"] }.pluck("failures").uniq
    shared = rows.select { |row| row["hosted_account_id"].nil? }.sole
    assert shared.fetch("overflow")
    assert_equal 1, shared.fetch("failures")
    assert_equal timestamp, shared.fetch("last_failed_at")

    other_row = attempts(second_workspace).sole
    assert_equal second, other_row.fetch("hosted_account_id")
    refute other_row.fetch("overflow")
    assert_operator other_row.fetch("last_failed_at"), :<=, db.select_value("SELECT clock_timestamp()")
    assert attempts(old_workspace).all? { |row| row["hosted_account_id"] }
  end

  private

  def add_attempt(workspace_id, account_id, at, failures: 1)
    sql(<<~SQL, workspace_id, account_id, failures, at)
      INSERT INTO hosted_adoption_attempts (workspace_id, hosted_account_id, failures, last_failed_at)
      VALUES ($1, $2, $3, $4)
    SQL
  end

  def attempts(workspace_id)
    sql(<<~SQL, workspace_id).to_a
      SELECT hosted_account_id, failures, last_failed_at, overflow
      FROM hosted_adoption_attempts
      WHERE workspace_id = $1
      ORDER BY hosted_account_id
    SQL
  end
end
