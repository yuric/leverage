class AddCreationTimeToUserSessions < ActiveRecord::Migration[8.1]
  def up
    add_column :user_sessions, :created_at, :datetime
    execute "UPDATE user_sessions SET created_at = expires_at - INTERVAL '30 days'"
    change_column_default :user_sessions, :created_at, from: nil, to: -> { "CURRENT_TIMESTAMP" }
    change_column_null :user_sessions, :created_at, false
  end

  def down
    remove_column :user_sessions, :created_at
  end
end
