# Null preserves unknown outcomes for instructions accepted before the
# worker began durably distinguishing preflight from a cancellation write.
class TrackRevocationCancelWrite < ActiveRecord::Migration[8.1]
  def change
    add_column :subscription_revocations, :cancel_write_started, :boolean
    change_column_default :subscription_revocations, :cancel_write_started, from: nil, to: false
  end
end
