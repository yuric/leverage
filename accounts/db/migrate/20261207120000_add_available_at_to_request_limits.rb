# The earliest time a value under a backoff (RequestLimit.backoff) may try
# again; null for every other limit. The column is only added and may be
# null, so an earlier release, which never writes it, runs on it.
class AddAvailableAtToRequestLimits < ActiveRecord::Migration[8.1]
  def change
    add_column :request_limits, :available_at, :datetime
  end
end
