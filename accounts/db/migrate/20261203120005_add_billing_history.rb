class AddBillingHistory < ActiveRecord::Migration[8.1]
  def change
    change_table :subscriptions do |t|
      t.datetime :started_at, :current_period_start, :cancellation_requested_at
      t.bigint :amount_cents
      t.string :currency, limit: 3
      t.string :interval
      t.integer :interval_count
      t.boolean :collection_paused, null: false, default: false
    end
    create_table :billing_activities do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.boolean :livemode, null: false
      t.string :subscription_id, :source, :kind, :actor, null: false
      t.uuid :actor_id
      t.string :event_id, :previous_plan, :plan, :provider_status
      t.bigint :amount_cents
      t.string :currency, limit: 3
      t.datetime :occurred_at, null: false
      t.index [:user_id, :livemode, :subscription_id, :source, :kind], unique: true, name: "billing_activity_evidence"
      t.index [:user_id, :livemode, :occurred_at, :id], name: "billing_activity_timeline"
    end
  end
end
