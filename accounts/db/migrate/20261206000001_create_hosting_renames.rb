class CreateHostingRenames < ActiveRecord::Migration[8.1]
  def change
    # An admin's renames of apps (FR-206, HA-28) waiting for the hosting
    # service: tried at once from the web task, then delivered by the
    # worker until the hosting service answers. rename_id is the account
    # service's ID of the rename, which makes a repeated one rename once.
    create_table :hosting_renames do |t|
      t.uuid :rename_id, null: false, index: { unique: true }
      t.string :app_id, limit: 12, null: false
      t.string :prefix, limit: 42, null: false
      t.datetime :available_at, null: false, index: true
      t.integer :attempts, null: false, default: 0
      t.datetime :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
    end
  end
end
