# One outstanding review per actor and account in each Stripe environment.
# Its opaque id is consumed under the same account lock as the Stripe write.
class SubscriptionReview < ApplicationRecord
  belongs_to :user
end
