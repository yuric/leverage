class LimitHostedAdoptionByWorkspace < ActiveRecord::Migration[8.1]
  def up
    change_column_null :hosted_adoption_attempts, :hosted_account_id, true
    add_column :hosted_adoption_attempts, :overflow, :boolean, default: false, null: false
    add_index :hosted_adoption_attempts, :workspace_id, unique: true, where: "hosted_account_id IS NULL",
      name: "index_hosted_adoption_overflow_on_workspace"
    backfill_overflow
  end

  private

  def backfill_overflow
    # Rebase future failures as the live throttle does after a clock step.
    execute <<~SQL
      UPDATE hosted_adoption_attempts
      SET last_failed_at = statement_timestamp()
      WHERE last_failed_at > statement_timestamp()
    SQL

    # Keep the ten most recently failing accounts in each primary pool.
    # The newest recent overflow failure starts the shared wait at tier one.
    execute <<~SQL
      WITH ranked AS (
        SELECT id, ROW_NUMBER() OVER (
          PARTITION BY workspace_id ORDER BY last_failed_at DESC, hosted_account_id
        ) AS position
        FROM hosted_adoption_attempts
      ), overflow AS (
        UPDATE hosted_adoption_attempts AS attempts
        SET overflow = true
        FROM ranked
        WHERE attempts.id = ranked.id AND ranked.position > 10
        RETURNING attempts.workspace_id, attempts.last_failed_at
      )
      INSERT INTO hosted_adoption_attempts (workspace_id, failures, last_failed_at, overflow)
      SELECT workspace_id, 1, MAX(last_failed_at), true
      FROM overflow
      WHERE last_failed_at > statement_timestamp() - interval '24 hours'
      GROUP BY workspace_id
    SQL
  end
end
