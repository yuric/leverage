# Outward actions an agent adds (FR-210 to FR-212, ADR 0043, proposed):
# the fourth seat permission, off for every seat; who added each action,
# its advisory condition and the builder's evidence of its latest start;
# and the task an agent's task was added from.
class AddAgentOutwardActions < ActiveRecord::Migration[8.1]
  def change
    add_column :seats, :may_add_actions, :boolean, null: false, default: false
    add_column :actions, :added_by_seat_id, :uuid
    add_column :actions, :condition, :text
    add_column :actions, :start_evidence, :jsonb
    add_check_constraint :actions, "condition IS NULL OR char_length(condition) BETWEEN 1 AND 500",
      name: "actions_condition_length"
    add_check_constraint :actions, "kind <> 'deploy' OR (condition IS NULL AND added_by_seat_id IS NULL)",
      name: "actions_deploy_is_the_owners"
    add_column :tasks, :added_from_task_id, :uuid
  end
end
