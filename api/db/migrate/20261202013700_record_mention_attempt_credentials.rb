# FR-129: keep the run credential that mention.started records. The id
# remains in the attempt's history when the credential row is removed.
class RecordMentionAttemptCredentials < ActiveRecord::Migration[8.1]
  def change
    add_column :mention_attempts, :credential_id, :uuid
  end
end
