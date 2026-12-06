# The subscription plans, which an admin edits on the admin page and the Mac
# reads from GET /subscription/plans (owner, 2026-12-02). The three plans of
# the earlier fixed list are created here with the Price ids that
# STRIPE_PRICE_STARTER, STRIPE_PRICE_PLUS and STRIPE_PRICE_PRO held, so
# billing goes on exactly as before. Nothing in this migration reads them
# again; Plan.seed_defaults! reads them on an empty database (ADR 0039). The fixed check on the plan columns becomes a foreign
# key to the plans, which are never deleted.
class CreatePlans < ActiveRecord::Migration[8.1]
  SEED = [
    { key: "pro", name: "Pro", amount_cents: 10_000, position: 1,
      support: "Private email support, answered within one business day" },
    { key: "starter", name: "Starter", amount_cents: 700, position: 2,
      support: "Community support through GitHub" },
    { key: "plus", name: "Plus", amount_cents: 2000, position: 3,
      support: "Private email support, answered within three business days" }
  ].freeze
  OLD_PLANS = "plan IN ('starter', 'plus', 'pro')".freeze

  def up
    create_table :plans do |t|
      t.string :key, null: false, index: { unique: true }
      t.string :name, null: false
      t.integer :amount_cents, null: false
      t.string :currency, null: false
      t.string :interval, null: false
      t.text :includes, array: true, null: false, default: []
      t.string :support, null: false
      t.integer :position, null: false
      t.boolean :offered, null: false, default: true
      t.string :stripe_price_id, limit: 255, index: { unique: true }
      t.text :former_stripe_price_ids, array: true, null: false, default: []
      t.timestamps
      t.check_constraint "key ~ '^[a-z][a-z0-9_]{1,30}$'", name: "valid_plan_key"
      t.check_constraint "amount_cents > 0", name: "positive_plan_amount"
      t.check_constraint "currency ~ '^[a-z]{3}$'", name: "valid_plan_currency"
      t.check_constraint "interval = 'month'", name: "valid_plan_interval"
    end
    seed_plans

    remove_check_constraint :subscriptions, name: "valid_subscription_plan"
    remove_check_constraint :checkout_attempts, name: "valid_checkout_plan"
    add_foreign_key :subscriptions, :plans, column: :plan, primary_key: :key
    add_foreign_key :checkout_attempts, :plans, column: :plan, primary_key: :key
  end

  def down
    remove_foreign_key :checkout_attempts, :plans
    remove_foreign_key :subscriptions, :plans
    add_check_constraint :checkout_attempts, OLD_PLANS, name: "valid_checkout_plan"
    add_check_constraint :subscriptions, "plan IS NULL OR #{OLD_PLANS}", name: "valid_subscription_plan"
    drop_table :plans
  end

  # Creates each plan that is not there yet, with the Price id its
  # environment variable holds at migration time, or none.
  def seed_plans
    SEED.each do |plan|
      price_id = ENV["STRIPE_PRICE_#{plan[:key].upcase}"].presence
      values = [plan[:key], plan[:name], plan[:amount_cents], "usd", "month", "{\"Everything in Leverage\"}",
        plan[:support], plan[:position], true, price_id].map { |value| connection.quote(value) }
      execute <<~SQL
        INSERT INTO plans (key, name, amount_cents, currency, interval, includes, support, position, offered,
          stripe_price_id, created_at, updated_at)
        VALUES (#{values.join(', ')}, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
        ON CONFLICT (key) DO NOTHING
      SQL
    end
  end
end
