# FR-207 to FR-209 (proposed, ADR 0042): Manage agents, a fourth seat
# permission, off (null) for every seat, existing ones included, and its
# limits, which have no default; the seat that added a seat, which replay rebuilds from
# seat.connected's actor; and the plan's agents count the owner's app sends.
# Everything is unused while LEVERAGE_AGENT_MANAGEMENT_ENABLED is off.
class AddAgentManagement < ActiveRecord::Migration[8.1]
  def change
    change_table :seats, bulk: true do |t|
      # Null: Manage agents is off. Else its limits, none with a default:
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
