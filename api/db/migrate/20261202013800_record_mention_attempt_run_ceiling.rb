# FR-129: the one cost report can record the isolated run's spend ceiling.
class RecordMentionAttemptRunCeiling < ActiveRecord::Migration[8.1]
  def change
    add_column :mention_attempts, :run_ceiling_reached, :boolean, null: false, default: false
    add_check_constraint :mention_attempts, "NOT run_ceiling_reached OR reported_at IS NOT NULL",
      name: "mention_attempts_run_ceiling_requires_report"
  end
end
