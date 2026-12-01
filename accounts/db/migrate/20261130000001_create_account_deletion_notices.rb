class CreateAccountDeletionNotices < ActiveRecord::Migration[8.1]
  def change
    # A deleted account's address stays here only until its confirmation is
    # delivered. The row refers to no other record.
    create_table :account_deletion_notices do |t|
      t.string :email_address, null: false, limit: 254
      t.datetime :available_at, null: false, index: true
      t.integer :attempts, null: false, default: 0
    end
  end
end
