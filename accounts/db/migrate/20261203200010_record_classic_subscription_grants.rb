class RecordClassicSubscriptionGrants < ActiveRecord::Migration[8.1]
  def change
    add_column :subscriptions, :grant_funded_plan, :string
    add_column :subscriptions, :grant_ends_at, :datetime
  end
end
