class RecordRestoredSubscriptionPrices < ActiveRecord::Migration[8.1]
  def change
    create_table :restored_subscription_prices, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.boolean :livemode, null: false
      t.string :price_id, null: false
      t.string :original_price_id, null: false
      t.index [:livemode, :price_id], unique: true
    end
  end
end
