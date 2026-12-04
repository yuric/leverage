# FR-128: a seat whose run failed ends its open mention attempt at once,
# so an attempt may also end failed.
class AllowFailedMentionAttemptEnding < ActiveRecord::Migration[8.1]
  def change
    remove_check_constraint :mention_attempts, "ending IN ('replied', 'timed_out', 'interrupted')",
      name: "mention_attempts_ending_kind"
    add_check_constraint :mention_attempts, "ending IN ('replied', 'timed_out', 'interrupted', 'failed')",
      name: "mention_attempts_ending_kind"
  end
end
