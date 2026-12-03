# A malformed BILLING_PURCHASE_ACCOUNTS lets no account start a purchase;
# the service says so once, when it starts, and keeps answering.
Rails.application.config.after_initialize do
  Billing.log_purchase_gate(Rails.logger)
end
