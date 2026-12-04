module Billing
  # Imports established dates and amounts through the bound customer.
  # Backfill never updates access or replays an instruction to Stripe.
  class HistoryBackfill
    def initialize(binding)
      @binding = binding
      @user = binding.user
      @customer = binding.customer_id
      @api = Billing.client.v1
    end

    def run
      return unless @binding.livemode == Billing.livemode?
      scope = { customer: @customer, limit: 100 }
      @api.subscriptions.list(scope.merge(status: "all")).auto_paging_each do |sub|
        History.milestones!(@user, sub) if sub.customer == @customer
      end
      match_completed_checkouts
      @api.invoices.list(scope).auto_paging_each do |invoice|
        next unless invoice.customer == @customer
        History.invoice!(@user, invoice)
        sub = invoice[:parent]&.[](:subscription_details)&.[](:subscription)
        next unless sub.is_a?(String) && invoice.status == "paid"
        revocations = SubscriptionRevocation.environment.where(user: @user, subscription_id: sub)
        import_refunds(invoice, sub, revocations)
        import_balance_credits(invoice, sub, revocations) if invoice[:post_payment_credit_notes_amount].to_i.positive?
      end
    end

    private

    def match_completed_checkouts
      CheckoutAttempt.where(user: @user, livemode: @binding.livemode, status: "complete").find_each do |attempt|
        next unless attempt.stripe_session_id
        session = @api.checkout.sessions.retrieve(attempt.stripe_session_id)
        next unless session.status == "complete" && session.customer == @customer && session.subscription.is_a?(String)
        evidence = BillingActivity.find_by(user: @user, livemode: @binding.livemode, subscription_id: session.subscription, kind: "started")
        next unless evidence
        BillingActivity.record!(user: @user, subscription_id: session.subscription, kind: "started", source: "start",
          occurred_at: evidence.occurred_at, actor: "customer", actor_id: attempt.user_id, plan: attempt.plan)
      end
    end

    # Only a payment that accounts for the whole charge establishes which
    # invoice its refunds belong to. The imported date is the refund's
    # creation date, with its most recently observed status alongside.
    def import_refunds(invoice, subscription_id, revocations)
      payments = @api.invoice_payments.list(invoice: invoice.id, limit: 100,
        expand: %w[data.payment.charge data.payment.payment_intent.latest_charge])
      payments.auto_paging_each do |entry|
        next unless entry.invoice == invoice.id && entry.status == "paid"
        charge = case entry.payment.type
        when "charge" then entry.payment.charge
        when "payment_intent" then entry.payment.payment_intent.latest_charge if entry.payment.payment_intent.respond_to?(:latest_charge)
        end
        next unless charge.respond_to?(:customer) && charge.customer == @customer && charge.currency == invoice.currency
        next unless entry.amount_paid.positive? && entry.amount_paid == charge.amount_captured
        @api.refunds.list(charge: charge.id, limit: 100).auto_paging_each do |refund|
          next unless refund.charge == charge.id && refund.currency == invoice.currency && refund.amount.to_i.positive?
          next unless %w[pending requires_action succeeded failed canceled].include?(refund.status)
          next if revocations.exists?(refund_id: refund.id)
          row = BillingActivity.record!(user: @user, subscription_id: subscription_id, source: refund.id, kind: "refund_created",
            occurred_at: Time.zone.at(refund.created), amount_cents: refund.amount, currency: refund.currency, provider_status: refund.status)
          row.update!(provider_status: refund.status) if row.provider_status != refund.status
        end
      end
    end

    # The note may also describe one of the cash refunds already imported.
    # Count only its separate credit to this customer's invoice balance.
    def import_balance_credits(invoice, subscription_id, revocations)
      notes = @api.credit_notes.list(invoice: invoice.id, limit: 100, expand: ["data.customer_balance_transaction"])
      notes.auto_paging_each do |note|
        next unless note.status == "issued" && note.invoice == invoice.id && note.customer == @customer
        next if revocations.exists?(credit_note_id: note.id)
        credit = note.customer_balance_transaction
        next unless credit.respond_to?(:amount) && credit.amount.negative? && credit.customer == @customer &&
          credit.credit_note == note.id && credit.currency == invoice.currency
        BillingActivity.record!(user: @user, subscription_id: subscription_id, source: credit.id, kind: "balance_credited",
          occurred_at: Time.zone.at(credit.created), amount_cents: -credit.amount, currency: credit.currency)
      end
    end
  end
end
