class CreateWorkspaceGrants < ActiveRecord::Migration[8.1]
  def change
    create_table :workspace_grants do |t|
      t.references :user_session, null: false, foreign_key: { on_delete: :cascade }
      t.string :token_digest, null: false, limit: 64, index: { unique: true }
      t.datetime :expires_at, null: false, index: true
    end
  end
end
