# When the subscription read last asked Stripe again for this Customer
# because a webhook may have been missed (Billing::Reread). A claim of the
# column is one UPDATE, so the once-per-30-seconds limit holds across web
# processes. The column is only added and may be null, so an earlier
# release, which never writes it, runs on it.
class AddRereadTimeToStripeCustomers < ActiveRecord::Migration[8.1]
  def change
    add_column :stripe_customers, :stripe_reread_at, :datetime
  end
end
