# UGX is now counted in hundredths, as Stripe's API carries it (5,000 UGX is
# 500000). A UGX plan amount an admin typed while billing was off was in
# whole shillings, so it is multiplied by 100 to keep its price. A plan that
# has or had a Stripe Price took its amount from that Price, which was
# already in hundredths, and is left as it is; the migration names each one
# so the operator can compare it with its Price. An amount that would not
# fit stops the migration and changes nothing.
class ScaleHandEnteredUgxPlanAmounts < ActiveRecord::Migration[8.1]
  LIMIT = 2_147_483_647
  HAND_ENTERED = "currency = 'ugx' AND stripe_price_id IS NULL AND cardinality(former_stripe_price_ids) = 0".freeze

  def up
    too_large = select_values("SELECT key FROM plans WHERE #{HAND_ENTERED} AND amount_cents > #{LIMIT / 100} ORDER BY key")
    if too_large.any?
      raise "UGX plan amounts too large to count in hundredths: #{too_large.join(', ')}. " \
        "Lower each amount (in whole shillings) on the admin page, then migrate again."
    end

    execute("UPDATE plans SET amount_cents = amount_cents * 100, updated_at = CURRENT_TIMESTAMP WHERE #{HAND_ENTERED}")
    select_rows("SELECT key, amount_cents FROM plans WHERE currency = 'ugx' AND NOT (#{HAND_ENTERED}) ORDER BY key")
      .each { |key, amount| say("Left UGX plan #{key} at #{amount} (from its Stripe Price): check it against the Price") }
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "hand-entered UGX amounts cannot be told apart once scaled"
  end
end
