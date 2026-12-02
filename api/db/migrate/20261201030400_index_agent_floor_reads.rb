# FR-124: look up floor events and page Ready tasks in claim order.
class IndexAgentFloorReads < ActiveRecord::Migration[8.1]
  def change
    add_index :events, %i[workspace_id type subject_id]
    add_index :tasks, "workspace_id, (CASE priority WHEN 'high' THEN 0 WHEN 'normal' THEN 1 ELSE 2 END), created_at, id",
      where: "state = 'ready' AND holder_seat_id IS NULL", name: "index_tasks_ready_in_claim_order"
  end
end
