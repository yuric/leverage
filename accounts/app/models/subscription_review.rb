# One outstanding review per actor and account in each Stripe environment.
# Its row id identifies retries to Stripe. The signed form authorizes changes.
class SubscriptionReview < ApplicationRecord
  belongs_to :user

  def confirmation
    self.class.verifier.generate(id, purpose: :change, expires_in: 15.minutes)
  end

  def self.for_confirmation(user, token, actor:)
    return unless token.is_a?(String) && token.bytesize.between?(1, 2048)

    id = verifier.verified(token, purpose: :change)
    find_by(id: id, user: user, actor: actor, livemode: Billing.livemode?) if id
  end

  def self.verifier = Rails.application.message_verifier(:subscription_review)
end
