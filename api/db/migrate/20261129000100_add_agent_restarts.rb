class AddAgentRestarts < ActiveRecord::Migration[8.1]
  def up
    add_column :seats, :run_restart_attempts, :integer, null: false, default: 0
    add_column :seats, :run_restart_due_at, :timestamptz
    add_column :seats, :run_restart_request_id, :uuid
    add_column :seats, :run_started_at, :timestamptz
    add_index :inbox_items, :about_id, unique: true, name: "one_open_agent_restart_item",
      where: "kind = 'agent_restart_failed' AND state = 'open'"
    execute <<~SQL
      UPDATE seats
      SET run_restart_due_at = CURRENT_TIMESTAMP + interval '1 minute'
      WHERE run_state = 'stopped' AND run_stop_reason = 'error'
        AND wanted_running AND enabled AND removed_at IS NULL AND credential_id IS NOT NULL
    SQL
  end

  def down
    remove_index :inbox_items, name: "one_open_agent_restart_item"
    remove_column :seats, :run_started_at
    remove_column :seats, :run_restart_request_id
    remove_column :seats, :run_restart_due_at
    remove_column :seats, :run_restart_attempts
  end
end
