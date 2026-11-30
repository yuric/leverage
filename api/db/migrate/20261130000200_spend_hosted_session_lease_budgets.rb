class SpendHostedSessionLeaseBudgets < ActiveRecord::Migration[8.1]
  def up
    add_column :sessions, :lease_remaining_us, :bigint
    add_column :sessions, :lease_wall_at, :timestamptz
    add_column :sessions, :lease_elapsed_us, :bigint
    add_column :sessions, :lease_expired_at, :timestamptz
    remove_column :sessions, :clock_paused
    remove_column :sessions, :lease_deadline_us
  end
end
