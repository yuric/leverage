class CreateAccounts < ActiveRecord::Migration[8.1]
  def change
    create_table :users, id: :uuid do |t|
      t.string :email_address, null: false, limit: 254, index: { unique: true }
      t.string :password_digest, null: false
      t.datetime :verified_at
      t.datetime :disabled_at
      t.timestamps
    end

    create_table :user_sessions do |t|
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      t.string :kind, null: false
      t.string :token_digest, null: false, limit: 64, index: { unique: true }
      t.datetime :expires_at, null: false, index: true
      t.check_constraint "kind IN ('browser', 'native')", name: "valid_session_kind"
    end

    create_table :account_mail_requests do |t|
      t.references :user, null: false, type: :uuid, foreign_key: { on_delete: :cascade }
      t.string :purpose, null: false
      t.datetime :available_at, null: false, index: true
      t.integer :attempts, null: false, default: 0
      t.index [:user_id, :purpose], unique: true
      t.check_constraint "purpose IN ('verify', 'recover')", name: "valid_mail_purpose"
    end

    create_table :request_limits, id: :string do |t|
      t.integer :attempts, null: false
      t.datetime :expires_at, null: false, index: true
    end
  end
end
