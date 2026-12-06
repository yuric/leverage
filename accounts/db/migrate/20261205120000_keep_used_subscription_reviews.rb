# A review whose Stripe answer was lost is the only record of who asked for
# its change. It is kept, marked used, so Stripe's signed event can still
# name that actor. Only one unused review per actor may be outstanding.
class KeepUsedSubscriptionReviews < ActiveRecord::Migration[8.1]
  def up
    add_column :subscription_reviews, :consumed_at, :datetime
    remove_index :subscription_reviews, %i[user_id livemode actor], unique: true
    add_index :subscription_reviews, %i[user_id livemode actor], unique: true, where: "consumed_at IS NULL",
      name: "index_subscription_reviews_outstanding"
  end

  # The earlier index allows one review per actor, used or not, so the
  # used ones go first. The release before this one deleted them anyway.
  def down
    execute "DELETE FROM subscription_reviews WHERE consumed_at IS NOT NULL"
    remove_index :subscription_reviews, name: "index_subscription_reviews_outstanding"
    add_index :subscription_reviews, %i[user_id livemode actor], unique: true
    remove_column :subscription_reviews, :consumed_at
  end
end
