namespace :billing do
  desc "Import dated subscription and invoice history for bound customers in the configured Stripe environment"
  task backfill_history: :environment do
    StripeCustomer.current_environment.find_each { |binding| Billing::HistoryBackfill.new(binding).run }
  end
end
