# FR-133, FR-142 to FR-145 and FR-153: task delegation, dependency
# tags, blocked releases, and the date the task entered its current state.
class AddDirectingTaskData < ActiveRecord::Migration[8.1]
  def up
    add_reference :tasks, :delegate_seat, type: :uuid, foreign_key: { to_table: :seats }
    add_column :tasks, :state_changed_at, :timestamptz
    backfill_state_times
    change_column_default :tasks, :state_changed_at, -> { "clock_timestamp()" }
    change_column_null :tasks, :state_changed_at, false
    add_index :tasks, [ :workspace_id, :state, :state_changed_at ]
    track_state_changes
    create_tags
    create_release_exclusions
  end

  def down
    drop_table :tag_release_exclusions
    drop_table :task_tags
    execute "DROP TRIGGER tasks_date_state_change ON tasks"
    execute "DROP FUNCTION leverage_date_task_state_change()"
    remove_columns :tasks, :state_changed_at, :delegate_seat_id
  end

  private

  # Released and expired builder leases return Working tasks to Ready.
  # Such events in Finishing keep the state. Group releases with the most
  # recent event that names the resulting state so both forms are distinct.
  # Then ignore repeated states, including multiple requests for outward
  # actions in the same transition to Finishing.
  def backfill_state_times
    execute <<~SQL
      WITH state_events AS (
        SELECT workspace_id, task_id, seq, at,
               CASE type
                 WHEN 'task.created' THEN
                   CASE payload->>'state' WHEN 'imaginarium' THEN 'ideas' ELSE payload->>'state' END
                 WHEN 'task.promoted' THEN 'backlog'
                 WHEN 'task.returned' THEN 'backlog'
                 WHEN 'task.ready' THEN 'ready'
                 WHEN 'task.claimed' THEN 'working'
                 WHEN 'task.submitted' THEN 'in_review'
                 WHEN 'task.done' THEN 'done'
                 WHEN 'task.cancelled' THEN 'cancelled'
                 WHEN 'action.requested' THEN 'finishing'
                 WHEN 'review.failed' THEN
                   CASE WHEN payload->>'lease_seat_id' IS NULL THEN 'ready' ELSE 'working' END
                 WHEN 'task.returned_for_rework' THEN
                   CASE WHEN payload->>'lease_seat_id' IS NULL THEN 'ready' ELSE 'working' END
               END AS state
        FROM events
        WHERE task_id IS NOT NULL AND type IN (
          'task.created', 'task.promoted', 'task.returned', 'task.ready', 'task.claimed', 'task.submitted',
          'task.done', 'task.cancelled', 'action.requested', 'review.failed', 'task.returned_for_rework',
          'task.released', 'task.lease_expired'
        )
      ),
      state_groups AS (
        SELECT *, count(state) OVER (PARTITION BY workspace_id, task_id ORDER BY seq) AS state_group
        FROM state_events
      ),
      resulting_states AS (
        SELECT workspace_id, task_id, seq, at,
               COALESCE(state, CASE max(state) OVER (PARTITION BY workspace_id, task_id, state_group)
                                 WHEN 'working' THEN 'ready'
                               END) AS state
        FROM state_groups
      ),
      changes AS (
        SELECT *, lag(state) OVER (PARTITION BY workspace_id, task_id ORDER BY seq) AS previous_state
        FROM resulting_states WHERE state IS NOT NULL
      ),
      latest AS (
        SELECT DISTINCT ON (workspace_id, task_id) workspace_id, task_id, at
        FROM changes
        WHERE state IS DISTINCT FROM previous_state
        ORDER BY workspace_id, task_id, seq DESC
      )
      UPDATE tasks AS task
      SET state_changed_at = latest.at
      FROM latest
      WHERE latest.workspace_id = task.workspace_id AND latest.task_id = task.id;

      UPDATE tasks SET state_changed_at = created_at WHERE state_changed_at IS NULL;
    SQL
  end

  def track_state_changes
    execute <<~SQL
      CREATE FUNCTION leverage_date_task_state_change() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        NEW.state_changed_at := clock_timestamp();
        RETURN NEW;
      END;
      $$;

      CREATE TRIGGER tasks_date_state_change
        BEFORE UPDATE OF state ON tasks
        FOR EACH ROW
        WHEN (OLD.state IS DISTINCT FROM NEW.state)
        EXECUTE FUNCTION leverage_date_task_state_change();
    SQL
  end

  def create_tags
    create_table :task_tags, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :task, type: :uuid, null: false, foreign_key: true
      t.references :target_task, type: :uuid, foreign_key: { to_table: :tasks }
      t.text :kind, null: false
      t.text :statement
      t.text :state, null: false, default: "open"
      t.integer :revision, null: false, default: 1
      t.text :resolution_source
      t.jsonb :resolution_evidence
      t.references :resolution_event, type: :uuid, foreign_key: { to_table: :events }
      t.text :downgrade_reason
      t.text :added_by_kind, null: false
      t.references :added_by_seat, type: :uuid, foreign_key: { to_table: :seats }
      t.timestamptz :added_at, null: false
      t.timestamptz :removed_at
      t.timestamptz :content_deleted_at

      t.index [ :task_id, :target_task_id ], unique: true, where: "target_task_id IS NOT NULL AND removed_at IS NULL",
        name: "index_task_tags_one_live_target_per_task"
      t.check_constraint "num_nonnulls(target_task_id, statement) <= 1 AND " \
        "(content_deleted_at IS NOT NULL OR num_nonnulls(target_task_id, statement) = 1)",
        name: "task_tags_one_target_or_statement"
      t.check_constraint "content_deleted_at IS NULL OR num_nonnulls(statement, downgrade_reason, resolution_evidence) = 0",
        name: "task_tags_deleted_content"
      t.check_constraint "char_length(statement) BETWEEN 1 AND 200", name: "task_tags_statement_length"
      t.check_constraint "kind IN ('blocked', 'warning')", name: "task_tags_kind"
      t.check_constraint "state IN ('open', 'resolved')", name: "task_tags_state"
      t.check_constraint "resolution_source IN ('holder', 'owner', 'named_task_done')", name: "task_tags_resolution_source"
      t.check_constraint "revision > 0", name: "task_tags_positive_revision"
      t.check_constraint "(added_by_kind = 'owner' AND added_by_seat_id IS NULL) OR " \
        "(added_by_kind = 'seat' AND added_by_seat_id IS NOT NULL)", name: "task_tags_added_by"
    end
  end

  def create_release_exclusions
    create_table :tag_release_exclusions, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :task, type: :uuid, null: false, foreign_key: true, index: false
      t.references :seat, type: :uuid, null: false, foreign_key: true
      t.jsonb :tag_revisions, null: false

      t.index [ :task_id, :seat_id ], unique: true
      t.check_constraint "jsonb_typeof(tag_revisions) = 'object' AND tag_revisions <> '{}'::jsonb",
        name: "tag_release_exclusions_nonempty_revisions"
    end
  end
end
