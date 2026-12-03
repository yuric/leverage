require "test_helper"
require Rails.root.join("db/migrate/20261203140001_scale_hand_entered_ugx_plan_amounts")

# Upgrading to UGX in hundredths keeps each existing UGX plan's price: an
# amount typed in whole shillings is scaled, one copied from a Stripe Price
# is not.
class UgxPlanAmountsMigrationTest < ActiveSupport::TestCase
  include StripeStub

  def add(key, amount, currency: "ugx", price: nil, former: [])
    plan = Plan.create!(key: key, name: key.capitalize, amount_cents: amount, currency: currency, interval: "month",
      includes: ["Everything in Leverage"], support: "Email", position: 10, offered: false, stripe_price_id: price)
    plan.update_columns(former_stripe_price_ids: former)
  end

  # Verbose, as bin/rails db:migrate runs it, so the operator sees what it says.
  def migrate
    verbose = ActiveRecord::Migration.verbose
    ActiveRecord::Migration.verbose = true
    out, = capture_io { ScaleHandEnteredUgxPlanAmounts.new.migrate(:up) }
    out
  ensure
    ActiveRecord::Migration.verbose = verbose
  end

  def amounts = Plan.where(key: %w[typed priced formerly dollars]).order(:key).pluck(:key, :amount_cents).to_h

  test "a typed shilling amount is scaled to hundredths and a Price's amount is left as it is" do
    add("typed", 5000)
    add("priced", 500_000, price: "price_test_ugx")
    add("formerly", 700_000, former: ["price_test_ugx_old"])
    add("dollars", 2000, currency: "usd")

    out = migrate

    assert_equal({ "dollars" => 2000, "formerly" => 700_000, "priced" => 500_000, "typed" => 500_000 }, amounts)
    assert_equal "5000 UGX a month", Plan.find_by!(key: "typed").price_text
    assert_equal "5000 UGX a month", Plan.find_by!(key: "priced").price_text
    assert_includes out, "Left UGX plan formerly at 700000 (from its Stripe Price): check it against the Price"
    assert_includes out, "Left UGX plan priced at 500000 (from its Stripe Price): check it against the Price"
    refute_includes out, "Left UGX plan typed"
  end

  test "a typed amount too large for hundredths stops the migration and changes nothing" do
    add("typed", 5000)
    add("huge", 21_474_837)

    error = assert_raises(StandardError) { migrate }

    assert_includes error.message, "UGX plan amounts too large to count in hundredths: huge."
    assert_equal [5000, 21_474_837], Plan.where(key: %w[typed huge]).order(:key).pluck(:amount_cents).reverse
  end
end
