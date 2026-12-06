# One outstanding review per actor and account in each Stripe environment.
# Its row id identifies retries to Stripe. The signed form authorizes changes.
# A review that is used or replaced is kept, marked consumed, while the
# webhook remembers event ids: if Stripe's answer to its request was lost,
# the signed event naming that request is the only evidence of the change,
# and the review is the only record of who confirmed it (History).
class SubscriptionReview < ApplicationRecord
  belongs_to :user

  scope :outstanding, -> { where(consumed_at: nil) }

  def confirmation
    self.class.verifier.generate(id, purpose: :change, expires_in: 15.minutes)
  end

  def self.for_confirmation(user, token, actor:)
    return unless token.is_a?(String) && token.bytesize.between?(1, 2048)

    id = verifier.verified(token, purpose: :change)
    outstanding.find_by(id: id, user: user, actor: actor, livemode: Billing.livemode?) if id
  end

  def self.prune
    where("created_at <= ?", StripeEvent::RETENTION.ago).delete_all
  end

  def self.verifier = Rails.application.message_verifier(:subscription_review)
end
