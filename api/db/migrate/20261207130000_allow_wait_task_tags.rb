# FR-222: a third tag kind, Wait. A Wait tag always names a task and never
# holds a statement (its named task may be forgotten once its content is
# deleted, as for the other kinds).
class AllowWaitTaskTags < ActiveRecord::Migration[8.1]
  def change
    remove_check_constraint :task_tags, "kind IN ('blocked', 'warning')", name: "task_tags_kind"
    add_check_constraint :task_tags, "kind IN ('blocked', 'warning', 'wait')", name: "task_tags_kind"
    add_check_constraint :task_tags,
      "kind <> 'wait' OR (statement IS NULL AND (target_task_id IS NOT NULL OR content_deleted_at IS NOT NULL))",
      name: "task_tags_wait_names_a_task"
  end
end
