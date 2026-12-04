# A confirmed operation outlives the account while Stripe can still settle
# its invoices. No email, receipt URL or unmasked payment method is kept.
class CreateSubscriptionRevocations < ActiveRecord::Migration[8.1]
  def change
    create_table :subscription_revocations, id: :uuid do |t|
      t.references :user, type: :uuid, foreign_key: { on_delete: :nullify }
      t.uuid :actor_id, null: false
      t.boolean :livemode, null: false
      t.string :subscription_id, null: false
      t.string :customer_id, null: false
      t.jsonb :quote, null: false
      t.datetime :reviewed_at, null: false
      t.datetime :revoked_at
      t.datetime :cleared_at
      t.string :status, null: false, default: "pending"
      t.string :problem
      t.string :credit_note_id
      t.string :refund_id
      t.datetime :available_at
      t.timestamps
      t.index %i[livemode subscription_id], unique: true
      t.index %i[livemode customer_id]
      t.index :available_at, where: "available_at IS NOT NULL"
      t.check_constraint "status IN ('pending','succeeded','failed','needs_review')", name: "valid_revocation_status"
    end
  end
end
