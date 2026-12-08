# FR-207 to FR-209 (ADR 0042): Manage agents, a fourth seat permission,
# and its limits; the seat that added a seat, which replay rebuilds from
# seat.connected's actor; and the plan's agents count the owner's app sends.
# Manage agents is on by default (owner, 2026-12-08), derived when it is
# read: null stores no choice of the owner's, so no row is written for the
# seats already there. Everything is unused while
# LEVERAGE_AGENT_MANAGEMENT_ENABLED is "false".
class AddAgentManagement < ActiveRecord::Migration[8.1]
  def change
    change_table :seats, bulk: true do |t|
      # Null: the default limits, unless a seat added this one (then off).
      # false: the owner turned it off. Else the owner's limits:
      # {"roles": [...], "credential_ids": [...], "providers": [...],
      # "most_at_once": 1..10}.
      t.jsonb :manage_agents
      t.uuid :added_by_seat_id
      t.index :added_by_seat_id
    end
    add_foreign_key :seats, :seats, column: :added_by_seat_id

    change_table :workspaces, bulk: true do |t|
      # Null with a sent time: unlimited (a build with no subscription
      # service). No sent time: the app has sent no count yet.
      t.integer :plan_agents_count
      t.timestamptz :plan_agents_count_sent_at
      t.check_constraint "plan_agents_count IS NULL OR plan_agents_count >= 0", name: "workspaces_plan_agents_count"
    end
  end
end
