class BindHostedOwnerAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :hosted_account_id, :uuid
    add_index :users, :hosted_account_id, unique: true
    add_column :sessions, :expires_at, :timestamptz
  end
end
