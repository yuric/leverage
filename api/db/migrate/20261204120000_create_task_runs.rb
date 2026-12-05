# FR-199 to FR-204: one row per run of a seat on a task, and the run's
# transcript. Neither is in the event log, and replay leaves them alone.
class CreateTaskRuns < ActiveRecord::Migration[8.1]
  def change
    create_table :task_runs, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.references :task, type: :uuid, null: false, foreign_key: true, index: false
      t.references :seat, type: :uuid, null: false, foreign_key: true, index: false
      # No foreign key: a credential can be removed while its runs stay.
      t.uuid :credential_id
      t.text :provider
      t.text :model
      t.integer :position, null: false
      t.text :run_key, null: false
      t.timestamptz :started_at, null: false
      t.text :interruption
      t.uuid :interruption_event_id
      t.timestamptz :ended_at
      t.text :provider_thread_id
      t.text :transcript_state, null: false
      t.text :unavailable_reason
      t.timestamptz :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.timestamptz :updated_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.index [ :workspace_id, :task_id ]
      t.index [ :task_id, :position ], unique: true
      t.index [ :task_id, :seat_id, :run_key ], unique: true
      t.check_constraint "position >= 1", name: "task_runs_position"
      t.check_constraint "interruption IN ('limit', 'signed_out')", name: "task_runs_interruption"
      t.check_constraint "char_length(provider_thread_id) BETWEEN 1 AND 200", name: "task_runs_provider_thread_id_length"
      t.check_constraint "transcript_state IN ('recording', 'complete', 'truncated', 'unavailable')",
        name: "task_runs_transcript_state"
      t.check_constraint "unavailable_reason IN ('connects_on_its_own', 'not_recorded')", name: "task_runs_unavailable_reason"
    end

    create_table :task_run_entries, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :task_run, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.integer :position, null: false
      t.text :kind, null: false
      t.text :text, null: false
      t.boolean :truncated, null: false
      t.timestamptz :recorded_at, null: false
      t.timestamptz :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.index [ :task_run_id, :position ], unique: true
      t.check_constraint "position BETWEEN 0 AND 499", name: "task_run_entries_position"
      t.check_constraint "kind IN ('prompt', 'agent', 'tool_call', 'tool_result', 'note')", name: "task_run_entries_kind"
      t.check_constraint "char_length(text) <= 8000", name: "task_run_entries_text_length"
    end
  end
end
