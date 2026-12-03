# A Checkout Session the service is about to ask Stripe for, or has asked
# for without learning the answer (Billing::Checkout): the exact request
# parameters and, in the row's id, its idempotency key. The row is
# committed before the request leaves, so a lost answer or a worker that
# exits never loses the key, and asking again sends the same request.
#
# A table of its own keeps every checkout_attempts row what the previous
# release expects, a session Stripe answered with. That release never reads
# this table, and its account deletion removes these rows through the
# cascade.
class CreateCheckoutRequests < ActiveRecord::Migration[8.1]
  def change
    create_table :checkout_requests, id: :uuid, default: nil do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.boolean :livemode, null: false
      t.string :plan, null: false
      t.jsonb :params, null: false
      t.timestamps
      # One per owner and Stripe environment.
      t.index %i[user_id livemode], unique: true
    end
    add_foreign_key :checkout_requests, :plans, column: :plan, primary_key: :key
  end
end
