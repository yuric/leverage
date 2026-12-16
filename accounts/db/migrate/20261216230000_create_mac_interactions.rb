class CreateMacInteractions < ActiveRecord::Migration[8.1]
  def change
    create_table :mac_interactions do |t|
      t.references :user, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.datetime :received_at, null: false
      t.integer :schema_version, null: false
      t.string :app, null: false
      t.string :build, null: false
      t.uuid :recording, null: false
      t.bigint :sequence, null: false
      t.bigint :elapsed_ms, null: false
      t.string :section, null: false
      t.string :kind, null: false
      t.string :control
      t.bigint :key_window_ms
      t.bigint :active_ms
      t.jsonb :details, null: false

      t.index [:user_id, :recording, :sequence], unique: true, name: "index_mac_interactions_on_event"
      t.index :recording
      t.index :received_at
    end
  end
end
