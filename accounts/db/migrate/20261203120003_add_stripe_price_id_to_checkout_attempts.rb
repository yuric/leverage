# The Price a Checkout Session was opened at, so that choosing the plan
# again answers the open session's page only while the plan is still at
# that Price (Billing::Checkout). Null for a row the previous release
# wrote, which never sets it: the Price is then read from Stripe.
class AddStripePriceIdToCheckoutAttempts < ActiveRecord::Migration[8.1]
  def change
    add_column :checkout_attempts, :stripe_price_id, :string, limit: 255
  end
end
