class AnchorHostedSessionLeases < ActiveRecord::Migration[8.1]
  def change
    add_column :sessions, :clock_paused, :boolean, null: false, default: false
    add_column :sessions, :lease_boot_id, :uuid
    add_column :sessions, :lease_deadline_us, :bigint
  end
end
