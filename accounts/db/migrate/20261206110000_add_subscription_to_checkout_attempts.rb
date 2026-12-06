# The Stripe subscription a completed Checkout attempt settled to, written
# when its session is read. A completed attempt without one is unrecorded:
# account deletion reads its session once and fills it in. The column is
# only added and may be null, so an earlier release, which writes no value,
# runs on it, and the attempts it completes are read once.
class AddSubscriptionToCheckoutAttempts < ActiveRecord::Migration[8.1]
  def change
    add_column :checkout_attempts, :stripe_subscription_id, :string, limit: 255
  end
end
