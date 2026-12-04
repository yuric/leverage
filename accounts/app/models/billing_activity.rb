# Dated evidence of billing outcomes. Hosted receipt URLs, contacts and
# payment-method details stay out. A user's rows are erased on deletion.
class BillingActivity < ApplicationRecord
  belongs_to :user
  LABELS = {
    "started" => "Subscription started", "ended" => "Subscription ended", "plan_changed" => "Plan changed",
    "cancellation_requested" => "Cancellation requested", "resumed" => "Renewal resumed",
    "payment_method_updated" => "Payment method updated", "paid" => "Invoice paid",
    "payment_failed" => "Payment failed", "revoked" => "Access revoked",
    "refund_created" => "Refund created", "balance_credited" => "Invoice balance credited",
    "refund_pending" => "Refund pending", "refund_succeeded" => "Refund succeeded", "refund_failed" => "Refund failed"
  }.freeze
  validates :kind, inclusion: { in: LABELS.keys }
  validates :actor, inclusion: { in: %w[customer admin stripe unknown] }

  # A subscription snapshot carries the cancellation second. An operation
  # or event is stronger evidence: claim the snapshot row once, then keep
  # distinct requests even when two are made within that same second.
  def self.cancellation!(user:, subscription_id:, occurred_at:, source: nil, **attributes)
    user.with_lock do
      requests = where(user: user, livemode: Billing.livemode?, subscription_id: subscription_id, kind: "cancellation_requested")
      dated = requests.where(occurred_at: occurred_at)
      fallback = "cancellation-date:#{occurred_at.to_i}"
      if source
        observed = dated.find_by(source: Digest::SHA256.hexdigest(fallback))
        if observed
          digest = Digest::SHA256.hexdigest(source)
          known = requests.find_by(source: digest)
          if known
            observed.destroy!
            known.update!(occurred_at: occurred_at)
          else
            observed.update!(source: digest)
          end
        end
      elsif dated.exists?
        return
      end
      record!(user: user, subscription_id: subscription_id, kind: "cancellation_requested",
        occurred_at: occurred_at, source: source || fallback, **attributes)
    end
  end

  def self.record!(user:, subscription_id:, source:, kind:, occurred_at:, actor: "unknown", **attributes)
    return unless occurred_at && subscription_id.present?
    # Stripe request idempotency keys are chosen by the caller. Keep a
    # digest so a third-party key containing an email or secret stays out.
    evidence = Digest::SHA256.hexdigest(source)
    scope = { user: user, livemode: Billing.livemode?, subscription_id: subscription_id, source: evidence, kind: kind }
    activity = find_or_create_by!(scope) do |row|
      row.assign_attributes(attributes.merge(occurred_at: occurred_at, actor: actor))
    end
    # A matching Checkout, operation response or signed event can arrive
    # after Stripe's object first established the start or actual end.
    additions = attributes.compact.select { |name, _| activity[name].nil? }
    additions[:actor] = actor if activity.actor == "unknown" && actor != "unknown"
    activity.update!(additions) if additions.any?
    activity
  end
end
