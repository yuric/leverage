class AddAccountAdministration < ActiveRecord::Migration[8.1]
  def change
    change_table :users do |t|
      t.string :role, null: false, default: "user"
      t.string :first_name
      t.string :last_name
      t.bigint :sign_in_count, null: false, default: 0
      t.datetime :last_sign_in_at
      t.boolean :stripe_email_pending, null: false, default: false
      t.bigint :email_revision, null: false, default: 0
    end
    add_check_constraint :users, "role IN ('user', 'admin')", name: "valid_account_role"
    add_index :users, "lower(first_name) text_pattern_ops", name: "index_users_on_first_name_prefix"
    add_index :users, "lower(last_name) text_pattern_ops", name: "index_users_on_last_name_prefix"
    add_index :users, :email_address, opclass: :text_pattern_ops, name: "index_users_on_email_prefix"

    create_table :admin_changes do |t|
      t.uuid :actor_id, null: false
      t.uuid :target_id
      t.string :field, null: false
      t.datetime :created_at, null: false
    end

    create_table :settings, id: :string do |t|
      t.integer :value, null: false
      t.check_constraint "value > 0", name: "positive_setting"
    end

    create_table :email_change_notices do |t|
      t.string :email_address, limit: 254, null: false
      t.datetime :available_at, null: false, index: true
      t.integer :attempts, default: 0, null: false
    end
    add_column :account_deletion_notices, :by_admin, :boolean, default: false, null: false
  end
end
