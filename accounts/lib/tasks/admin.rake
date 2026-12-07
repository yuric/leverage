namespace :accounts do
  desc "Make the existing account named by EMAIL an admin"
  task make_admin: :environment do
    user = User.find_by(email_address: ENV["EMAIL"].to_s)
    abort "No account has that email." unless user
    user.with_lock { user.update!(role: "admin") }
  end

  # After a database restore: DELETIONS holds the service's ACCOUNT_DELETED
  # log lines since a minute before RESTORE_POINT, which run-job.sh
  # reapply-deletions reads. A line that does not verify is skipped and
  # counted; the others are applied.
  desc "Delete again each account that DELETIONS logs as deleted since a minute before RESTORE_POINT"
  task reapply_deletions: :environment do
    restore_point = begin
      Time.iso8601(ENV["RESTORE_POINT"].to_s)
    rescue ArgumentError
      abort "Set RESTORE_POINT to the restore point in UTC, as YYYY-MM-DDTHH:MM:SSZ."
    end
    counts = AccountDeletionLog.reapply(ENV["DELETIONS"], restore_point)
    puts "Account deletions re-applied: #{counts[:reapplied]}. Already absent: #{counts[:absent]}. " \
      "Kept, created at or after the restore point: #{counts[:kept]}. " \
      "Logged over a minute before the restore point: #{counts[:before]}. " \
      "Skipped, not verified or later than now: #{counts[:skipped]}."
  end

  desc "Retry pending Stripe Customer email changes"
  task sync_stripe_emails: :environment do
    pending = 0
    User.where(stripe_email_pending: true).find_each { |user| pending += 1 unless user.sync_stripe_email! }
    abort "#{pending} customer email updates are still pending." if pending.positive?
  end

  desc "Close every Checkout request: expire its session if Stripe lists one, and remove it"
  task close_checkout_requests: :environment do
    left, failed, refused = CheckoutRequest.none? ? [0, 0, 0] : Billing::Checkout.close_requests
    # Every failure was Stripe refusing the key: waiting cannot help.
    if failed.positive? && refused == failed
      abort "Stripe refused the service's key for every account it tried, and #{left} Checkout requests are still " \
        "pending. The Stripe key was refused: check the key and its permissions, then run this again."
    end
    if failed.positive?
      abort "Checkout requests could not be closed for #{failed} account#{'s' unless failed == 1}, and #{left} " \
        "Checkout requests are still pending. Run this again in five minutes."
    end
    abort "#{left} Checkout requests are still pending. Run this again in five minutes." if left.positive?
    puts "No Checkout request is pending"
  end
end
