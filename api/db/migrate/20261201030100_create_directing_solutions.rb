# FR-137 to FR-141: suggestions, access requests and the owner's replies.
class CreateDirectingSolutions < ActiveRecord::Migration[8.1]
  def up
    add_column :questions, :solutions, :jsonb
    constrain_solutions(:questions)
    change_inbox_items
    create_access_requests
    create_access_responses
    create_inbox_notes
  end

  private

  def constrain_solutions(table)
    add_check_constraint table, <<~SQL.squish, name: "#{table}_solutions_count"
      CASE WHEN solutions IS NULL THEN true
           WHEN jsonb_typeof(solutions) = 'array' THEN jsonb_array_length(solutions) BETWEEN 2 AND 3
           ELSE false END
    SQL
  end

  def change_inbox_items
    change_table :inbox_items, bulk: true do |t|
      t.integer :revision, null: false, default: 1
      t.text :recommended_choice
      t.text :recommendation_reason
      t.jsonb :suggested_value
      t.index [ :workspace_id, :about_kind, :about_id, :opened_at ], where: "state = 'open'",
        name: "index_inbox_items_open_by_subject"
      t.check_constraint "revision > 0", name: "inbox_items_positive_revision"
      t.check_constraint "(recommended_choice IS NULL) = (recommendation_reason IS NULL) AND " \
        "(suggested_value IS NULL OR recommended_choice IS NOT NULL)", name: "inbox_items_recommendation"
    end
  end

  def create_access_requests
    create_table :access_requests, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :task, type: :uuid, null: false, foreign_key: true
      t.references :asking_seat, type: :uuid, null: false, foreign_key: { to_table: :seats }
      t.references :hold, type: :uuid, null: false, foreign_key: true, index: { unique: true }
      t.jsonb :solutions
      t.timestamptz :opened_at, null: false
    end
    constrain_solutions(:access_requests)

    # Request access used the authenticated seat as the hold's actor.
    # Retain those requests under their existing hold ids so open and
    # resolved Needs you items continue to address the same request.
    execute <<~SQL
      INSERT INTO access_requests (id, workspace_id, task_id, asking_seat_id, hold_id, opened_at)
      SELECT hold.id, hold.workspace_id, hold.task_id, seat.id, hold.id, hold.opened_at
      FROM holds AS hold
      JOIN seats AS seat ON seat.workspace_id = hold.workspace_id AND seat.id = hold.opened_by_id
      WHERE hold.reason = 'access' AND hold.opened_by_kind = 'seat';
    SQL
  end

  def create_access_responses
    create_table :access_responses, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :access_request, type: :uuid, null: false, foreign_key: true, index: false
      t.text :text
      t.boolean :settles, null: false
      t.timestamptz :created_at, null: false
      t.timestamptz :read_at

      t.index [ :access_request_id, :created_at, :id ], where: "read_at IS NULL",
        name: "index_access_responses_unread_in_order"
      t.index :access_request_id
      t.check_constraint "read_at IS NULL OR read_at >= created_at", name: "access_responses_read_after_creation"
    end
  end

  def create_inbox_notes
    create_table :inbox_notes, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :inbox_item, type: :uuid, null: false, foreign_key: true, index: false
      t.text :text
      t.timestamptz :created_at, null: false

      t.index [ :inbox_item_id, :created_at, :id ]
    end
  end
end
