# A verified account's failed local-password proofs, serialized by the setup lock.
class HostedAdoptionAttempt < ApplicationRecord
  INITIAL_ATTEMPTS = 10
  RETRY_DELAYS = [ 60, 120, 240, 480, 900 ].freeze

  def retry_after(now)
    return 0 unless persisted? && failures >= INITIAL_ATTEMPTS

    # A backward wall-clock step starts at most one fresh wait.
    update!(last_failed_at: now) if last_failed_at > now
    (last_failed_at + RETRY_DELAYS.fetch(failures - INITIAL_ATTEMPTS) - now).ceil
  end

  def record_failure!(now)
    previous = persisted? && last_failed_at > now - 1.hour ? failures : 0
    maximum = INITIAL_ATTEMPTS + RETRY_DELAYS.size - 1
    update!(failures: [ previous + 1, maximum ].min, last_failed_at: now)
  end
end
