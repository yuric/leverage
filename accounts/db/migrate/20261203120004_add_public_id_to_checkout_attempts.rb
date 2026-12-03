# The id the app names a Checkout attempt by (FR-010): the Checkout
# request's id, which the Stripe session also carries in its metadata, so
# it is unguessable and bound to that session, unlike the row's id, which a
# restored database can give to another attempt. Null for a row an earlier
# release wrote: Checkout fills it from the session when it reopens one.
class AddPublicIdToCheckoutAttempts < ActiveRecord::Migration[8.1]
  def change
    add_column :checkout_attempts, :public_id, :string, limit: 36
    add_index :checkout_attempts, :public_id, unique: true
  end
end
