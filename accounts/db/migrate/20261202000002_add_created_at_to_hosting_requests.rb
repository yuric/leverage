# When each hosting request was first written, so the backlog metric is its
# real age (HostingRequest.report_backlog). An existing row's age is the
# estimate the metric used until now: its available_at less the waits its
# failed attempts set (HostingRequest.backoff).
class AddCreatedAtToHostingRequests < ActiveRecord::Migration[8.1]
  def up
    add_column :hosting_requests, :created_at, :datetime
    execute <<~SQL
      UPDATE hosting_requests SET created_at = available_at - make_interval(secs => (
        SELECT COALESCE(SUM(LEAST(power(2, LEAST(attempt, 10)), 900)), 0)
        FROM generate_series(0, hosting_requests.attempts - 1) AS attempt
      ))
    SQL
    change_column_null :hosting_requests, :created_at, false
    change_column_default :hosting_requests, :created_at, from: nil, to: -> { "CURRENT_TIMESTAMP" }
  end

  def down
    remove_column :hosting_requests, :created_at
  end
end
