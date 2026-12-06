class CreateHostingRenames < ActiveRecord::Migration[8.1]
  def change
    # An admin's rename of an app (FR-206, HA-28), one row per app: the
    # rename waiting for the hosting service (pending), or the last one's
    # outcome, which the app's admin page shows. rename_id is the account
    # service's ID of the rename, which makes a repeated one rename once;
    # from_name is the app's name when it was asked for, so the worker
    # sends nothing once the app has another.
    create_table :hosting_renames do |t|
      t.uuid :rename_id, null: false, index: { unique: true }
      t.string :app_id, limit: 12, null: false, index: { unique: true }
      t.string :prefix, limit: 42, null: false
      t.string :from_name, limit: 63, null: false
      t.string :state, null: false, default: "pending"
      t.string :outcome, limit: 63
      t.string :last_error, limit: 63
      t.datetime :available_at, null: false, index: true
      t.integer :attempts, null: false, default: 0
      t.datetime :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.datetime :finished_at
      t.check_constraint "state IN ('pending', 'done', 'refused', 'superseded', 'gave_up')", name: "valid_hosting_rename_state"
    end
  end
end
