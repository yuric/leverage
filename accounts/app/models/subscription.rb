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

  def ongoing?
    ONGOING.include?(status)
  end

  def ending?
    cancel_at_period_end? || cancel_at.present?
  end

  def ended?
    !ongoing? && status != "incomplete"
  end

  def payment_due?
    payment_due_by.present?
  end

  # Whether Stripe would still charge this subscription: it has not ended
  # and either a payment is due or another period follows. One set to end
  # at or before its period's end takes no further payment, so deleting the
  # account forfeits only the rest of the paid period (owner, 2026-11-30).
  def still_billed?
    # Its first invoice can still be paid, for about 23 hours, and then it
    # bills; otherwise Stripe ends it as incomplete_expired.
    return true if status == "incomplete"
    return false unless ongoing?
    return true if payment_due? || %w[past_due unpaid].include?(status)

    ends_with_period = cancel_at_period_end || (cancel_at && current_period_end && cancel_at <= current_period_end)
    !ends_with_period
  end

  def clear_payment_due
    assign_attributes(failed_invoice_id: nil, failed_amount_cents: nil, failed_currency: nil,
      first_failed_at: nil, payment_due_by: nil)
  end

  def state
    return NONE unless plan && SHOWN.include?(status)

    summary = payment_method_summary
    shown = if payment_due?
      due = { plan: plan, amount_cents: failed_amount_cents, declined_on: time(first_failed_at), pay_by: time(payment_due_by) }
      # The failed invoice's Stripe id, as receipts name a paid one: the
      # same through every failure of that invoice, however its first
      # failure is revised, so that a client can tell one failed payment
      # from another without comparing amounts and dates.
      due[:invoice_id] = failed_invoice_id if failed_invoice_id
      # The amount is in this currency's minor unit, as Stripe reports it:
      # yen have none, so 1500 is ¥1,500.
      due[:currency] = failed_currency if failed_currency
      # The end of the paid period: the day the subscription ends if it is
      # cancelled while the payment is due.
      due[:period_ends_on] = time(current_period_end) if current_period_end
      { status: "payment_due", payment_due: due }
    elsif ending?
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
