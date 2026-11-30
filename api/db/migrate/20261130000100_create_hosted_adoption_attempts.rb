class CreateHostedAdoptionAttempts < ActiveRecord::Migration[8.1]
  def change
    create_table :hosted_adoption_attempts, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.uuid :hosted_account_id, null: false
      t.integer :failures, null: false
      t.timestamptz :last_failed_at, null: false
      t.index [ :workspace_id, :hosted_account_id ], unique: true
    end
  end
end
