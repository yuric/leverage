# The subscription service's own tables (ADR 0023, FR-021 to FR-023). They
# hold billing state per hosted account and no card data: Stripe's pages
# collect the card, and only the payment method summary of FR-016 is kept.
class CreateSubscriptionTables < ActiveRecord::Migration[8.1]
  PLANS = "plan IN ('starter', 'plus', 'pro')".freeze

  def change
    # The binding of a hosted account to its Stripe Customer, per Stripe
    # environment. No cascade: account deletion removes these rows itself,
    # after checking that Stripe no longer bills (ADR 0023), and any other
    # delete of a bound account is refused.
    create_table :stripe_customers do |t|
      t.references :user, type: :uuid, null: false, foreign_key: true, index: false
      t.boolean :livemode, null: false
      t.string :customer_id, null: false, limit: 255, index: { unique: true }
      t.timestamps
      t.index %i[user_id livemode], unique: true
    end

    # The last snapshot of the owner's subscription read from Stripe.
    create_table :subscriptions do |t|
      t.references :user, type: :uuid, null: false, foreign_key: true, index: false
      t.boolean :livemode, null: false
      t.string :stripe_subscription_id, null: false, limit: 255, index: { unique: true }
      t.datetime :stripe_created_at, null: false
      t.string :plan
      t.string :status, null: false
      t.datetime :current_period_end
      t.boolean :cancel_at_period_end, null: false, default: false
      t.datetime :cancel_at
      t.datetime :ended_at
      # While a payment is due: the failed invoice, its amount, its first
      # failed attempt and the date the retries end (first failure + 14 days).
      t.string :failed_invoice_id, limit: 255
      t.integer :failed_amount_cents
      t.string :failed_currency, limit: 3
      t.datetime :first_failed_at
      t.datetime :payment_due_by
      # The payment method summary of FR-016.
      t.string :payment_method_kind
      t.string :card_brand
      t.string :card_last4, limit: 4
      t.integer :card_exp_month
      t.integer :card_exp_year
      t.timestamps
      t.index %i[user_id livemode], unique: true
      t.check_constraint "plan IS NULL OR #{PLANS}", name: "valid_subscription_plan"
    end

    # One Checkout attempt per owner may be open at a time (FR-011).
    create_table :checkout_attempts do |t|
      t.references :user, type: :uuid, null: false, foreign_key: true
      t.boolean :livemode, null: false
      t.string :plan, null: false
      t.string :status, null: false, default: "open"
      t.string :stripe_session_id, limit: 255, index: { unique: true }
      t.datetime :expires_at
      t.timestamps
      t.index %i[user_id livemode], unique: true, where: "status = 'open'", name: "index_checkout_attempts_one_open"
      t.check_constraint PLANS, name: "valid_checkout_plan"
      t.check_constraint "status IN ('open', 'complete', 'expired')", name: "valid_checkout_status"
    end

    # Handled Stripe event ids, so a repeated delivery does nothing.
    create_table :stripe_events, id: :string, limit: 255 do |t|
      t.string :event_type, null: false
      t.boolean :livemode, null: false
      t.datetime :created_at, null: false, index: true
    end
  end
end
