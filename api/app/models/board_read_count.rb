# One board read a seat made in the last 60 seconds: the rate-limit count
# of GET /v1/board (FR-214, ADR 0044 decision 9, proposed). Kept in the
# database, keyed by seat, as earlier-password attempts are, so it holds
# across API processes and restarts. Not a replay table: it is the only row
# the board read writes, and Reads::ProjectBoard counts through record!
# here, since no file under lib/leverage/reads/ writes. Each read deletes
# its seat's rows older than the window before it counts, so a seat keeps
# at most PER_WINDOW rows and the sweep need not prune them; seats are
# never deleted.
class BoardReadCount < ApplicationRecord
  PER_WINDOW = 30
  WINDOW_SECONDS = 60

  # The 429 transport error, outside the registry refusals.
  class Limited < StandardError
    attr_reader :retry_after

    def initialize(retry_after)
      @retry_after = retry_after
      super("Too many board reads. Wait and try again")
    end
  end

  # Counts one read of the seat, under a lock on the seat's count, or
  # raises Limited with the whole seconds until its oldest read leaves the
  # window. Rows older than the window are deleted as it goes.
  def self.record!(seat)
    transaction do
      connection = lease_connection
      connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{connection.quote("board_read:#{seat.id}")}, 0))")
      now = connection.select_value("SELECT clock_timestamp()")
      reads = where(seat_id: seat.id)
      reads.where(read_at: ..(now - WINDOW_SECONDS)).delete_all
      times = reads.order(:read_at).pluck(:read_at)
      raise Limited, [ (times.first + WINDOW_SECONDS - now).ceil, 1 ].max if times.size >= PER_WINDOW

      create!(workspace_id: seat.workspace_id, seat_id: seat.id, read_at: now)
    end
  end
end
