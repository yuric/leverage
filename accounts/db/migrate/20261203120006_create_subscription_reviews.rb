class CreateSubscriptionReviews < ActiveRecord::Migration[8.1]
  def change
    create_table :subscription_reviews, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.boolean :livemode, null: false
      t.string :actor, null: false
      t.jsonb :terms, null: false
      t.datetime :created_at, null: false
      t.index %i[user_id livemode actor], unique: true
    end
  end
end
