# Earlier local-password retries. Proofs run under the setup and workspace locks.
class HostedAdoptionAttempt < ApplicationRecord
  INITIAL_ATTEMPTS = 10
  PRIMARY_ACCOUNTS = 10
  HISTORY = 24.hours
  QUIET_INTERVAL = 1.hour
  RETRY_DELAYS = [ 60, 120, 240, 480, 900 ].freeze

  def self.for_proof(workspace_id:, hosted_account_id:, now:)
    scope = where(workspace_id: workspace_id)
    scope.where("last_failed_at <= ?", now - HISTORY).delete_all
    # A backward database-clock step starts at most one fresh wait.
    scope.where("last_failed_at > ?", now).update_all(last_failed_at: now)

    account = scope.find_or_initialize_by(hosted_account_id: hosted_account_id)
    return [ account ] if account.persisted? && !account.overflow?

    if scope.where(overflow: false).count < PRIMARY_ACCOUNTS
      account.overflow = false
      return [ account ]
    end

    account.overflow = true
    overflow = scope.find_or_initialize_by(hosted_account_id: nil)
    overflow.overflow = true
    [ account, overflow ]
  end

  def retry_after(now)
    return 0 unless persisted? && failures >= initial_attempts

    (last_failed_at + RETRY_DELAYS.fetch(failures - initial_attempts) - now).ceil
  end

  def record_failure!(now)
    quiet_intervals = persisted? ? (now - last_failed_at).div(QUIET_INTERVAL.to_i) : 0
    previous = [ failures.to_i - quiet_intervals, 0 ].max
    maximum = initial_attempts + RETRY_DELAYS.size - 1
    update!(failures: [ previous + 1, maximum ].min, last_failed_at: now)
  end

  private

  def initial_attempts
    hosted_account_id.nil? ? 1 : INITIAL_ATTEMPTS
  end
end
