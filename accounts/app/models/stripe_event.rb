# A Stripe event id the webhook has handled. The primary key makes a repeated
# delivery a no-op.
class StripeEvent < ApplicationRecord
  RETENTION = 30.days
end
