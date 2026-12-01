namespace :accounts do
  desc "Make the existing account named by EMAIL an admin"
  task make_admin: :environment do
    user = User.find_by(email_address: ENV["EMAIL"].to_s)
    abort "No account has that email." unless user
    user.with_lock { user.update!(role: "admin") }
  end

  desc "Retry pending Stripe Customer email changes"
  task sync_stripe_emails: :environment do
    pending = 0
    User.where(stripe_email_pending: true).find_each { |user| pending += 1 unless user.sync_stripe_email! }
    abort "#{pending} customer email updates are still pending." if pending.positive?
  end
end
