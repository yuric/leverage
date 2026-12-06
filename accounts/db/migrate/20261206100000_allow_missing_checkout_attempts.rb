# A completed Checkout attempt whose session Stripe twice answers it does
# not hold (resource_missing) becomes `missing`: account deletion reads it
# no more, after the Customer's running subscriptions are recorded. The
# constraint only widens; an earlier release ignores the new status.
class AllowMissingCheckoutAttempts < ActiveRecord::Migration[8.1]
  BEFORE = "status IN ('open', 'complete', 'expired')".freeze
  AFTER = "status IN ('open', 'complete', 'expired', 'missing')".freeze

  def up
    remove_check_constraint :checkout_attempts, name: "valid_checkout_status"
    add_check_constraint :checkout_attempts, AFTER, name: "valid_checkout_status"
  end

  # The session was paid, so the attempt goes back to what it was.
  def down
    execute "UPDATE checkout_attempts SET status = 'complete' WHERE status = 'missing'"
    remove_check_constraint :checkout_attempts, name: "valid_checkout_status"
    add_check_constraint :checkout_attempts, BEFORE, name: "valid_checkout_status"
  end
end
