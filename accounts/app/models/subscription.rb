# The owner's subscription as the service last read it from Stripe (ADR
# 0023). `state` is the answer to "what is this owner's subscription?"
# (FR-021), in the shape the Mac's SubscriptionState decodes (FR-023).
class Subscription < ApplicationRecord
  belongs_to :user

  # A subscription in one of these states has not ended; Checkout is refused
  # and Change plan applies instead.
  ONGOING = %w[active trialing past_due unpaid paused].freeze
  # The states the app shows as a subscription.
  SHOWN = %w[active trialing past_due unpaid].freeze
  NONE = { status: "none" }.freeze

  scope :current_environment, -> { where(livemode: Billing.livemode?) }

  def self.for(user)
    current_environment.find_by(user: user)
  end

  def self.state_for(user)
    self.for(user)&.state || NONE
  end

  def ongoing?
    ONGOING.include?(status)
  end

  def ended?
    !ongoing? && status != "incomplete"
  end

  def payment_due?
    payment_due_by.present?
  end

  def clear_payment_due
    assign_attributes(failed_invoice_id: nil, failed_amount_cents: nil, failed_currency: nil,
      first_failed_at: nil, payment_due_by: nil)
  end

  def state
    return NONE unless plan && SHOWN.include?(status)

    summary = payment_method_summary
    shown = if payment_due?
      { status: "payment_due", payment_due: { plan: plan, amount_cents: failed_amount_cents,
        declined_on: time(first_failed_at), pay_by: time(payment_due_by) } }
    elsif cancel_at_period_end || cancel_at
      { status: "cancelled", plan: plan, ends_on: time(cancel_at || current_period_end) }
    else
      { status: "active", plan: plan, renews_on: time(current_period_end) }
    end
    summary ? shown.merge(payment_method: summary) : shown
  end

  private

  # ISO 8601 in UTC, whole seconds: what the Mac's .iso8601 decoder reads.
  def time(value)
    value&.utc&.iso8601
  end

  def payment_method_summary
    return unless payment_method_kind

    summary = { kind: payment_method_kind }
    return summary unless card_last4

    summary.merge(brand: card_brand, last4: card_last4, exp_month: card_exp_month, exp_year: card_exp_year)
  end
end
