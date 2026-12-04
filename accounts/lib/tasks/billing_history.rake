namespace :billing do
  desc "Import dated subscription and invoice history for bound customers in the configured Stripe environment"
  task backfill_history: :environment do
    abort "Configure billing before importing customer history." unless Billing.configured?
    succeeded = 0
    failed = 0
    StripeCustomer.current_environment.find_each do |binding|
      Billing::HistoryBackfill.new(binding).run
      succeeded += 1
    rescue StandardError => error
      # The provider message can contain addresses, raw IDs, or receipt
      # links. Report only the type and keep importing later customers.
      warn "Billing history import failed for a customer (#{error.class.name})."
      failed += 1
    end
    summary = "Billing history import: #{succeeded} completed, #{failed} failed."
    abort summary if failed.positive?
    puts summary
  end
end
