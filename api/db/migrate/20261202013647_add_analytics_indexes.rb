# FR-168, docs/analytics/PRD.md "Build order" step 1: the indexes the
# Analytics read needs to answer over a period with set-based queries.
# Events are counted by type and effective time, steps are clipped to the
# period by their opened and closed times, and Needs you items are counted
# by when they opened. Each is led by workspace_id, as the tables' other
# indexes are. No table, event, step kind or hold reason changes.
class AddAnalyticsIndexes < ActiveRecord::Migration[8.1]
  def change
    add_index :events, %i[workspace_id type effective_at]
    add_index :task_steps, %i[workspace_id opened_at]
    add_index :task_steps, %i[workspace_id closed_at]
    add_index :inbox_items, %i[workspace_id opened_at]
  end
end
