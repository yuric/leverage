# Counts the writes of a subscription's snapshot read from Stripe, a no-op
# write included, so a read that started before another write can tell it
# is stale (Billing::Sync). updated_at cannot: a write that changes nothing
# leaves it, and plan changes derive their idempotency keys from it.
class AddSyncVersionToSubscriptions < ActiveRecord::Migration[8.1]
  def change
    add_column :subscriptions, :sync_version, :bigint, null: false, default: 0
  end
end
