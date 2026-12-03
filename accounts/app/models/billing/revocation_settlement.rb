module Billing
  # Only the reviewed subscription's items and invoices are touched.
  # Issue the credit note and its refund as one Stripe operation. Its
  # metadata is searchable on the invoice even after key expiration.
  class RevocationSettlement
    Review = RevocationQuote::Review

    def initialize(operation)
      @op = operation
      @api = Billing.settlement_client.v1
    end

    def run
      return unless @op.livemode == Billing.livemode?
      cancel! unless @op.revoked_at
      return if @op.destroyed? || !@op.reload.revoked_at

      remote = @api.subscriptions.retrieve(@op.subscription_id)
      reader = RevocationQuote.new(remote, @op.customer_id)
      @op.with_lock { settle_items!(reader) }
      @op.with_lock { settle_payment!(reader) }
    end

    private

    def cancel!
      # Plan changes also lock the account. Confirm the reviewed terms
      # immediately before the cancellation, including the source of funds.
      user = @op.user
      action = lambda do
        @op.with_lock do
          next if @op.revoked_at
          remote = @api.subscriptions.retrieve(@op.subscription_id, { expand: Sync::EXPAND })
          reader = RevocationQuote.new(remote, @op.customer_id)
          if remote.status == "canceled"
            unless remote.cancellation_details&.comment == @op.id
              raise Review, "This subscription ended outside the confirmed revocation. Review it in Stripe."
            end
          else
            unless @op.reviewed_at >= SubscriptionRevocation::TTL.ago && reader.quote(at: @op.reviewed_at.to_i) == @op.quote
              # No Stripe write happened. The owner can review new terms.
              @op.destroy!
              next
            end
            remote = @api.subscriptions.cancel(@op.subscription_id, { invoice_now: false, prorate: false,
              cancellation_details: { comment: @op.id }, expand: Sync::EXPAND })
          end
          raise Review, "Stripe did not confirm cancellation." unless remote.id == @op.subscription_id &&
            remote.status == "canceled" && remote.ended_at
          Sync.apply!(remote, actor: "admin", actor_id: @op.actor_id, source: @op.id)
          @op.update!(revoked_at: Time.zone.at(remote.ended_at), available_at: Time.current)
          @op.record_activity("revoked")
        end
      end
      user ? user.with_lock(&action) : action.call
    end

    def settle_items!(reader)
      if @op.quote["review_problem"]
        if reader.pending_items.empty? && reader.subscription_invoices.none? { |inv| %w[draft open].include?(inv.status) }
          @op.update!(cleared_at: Time.current) unless @op.cleared_at
        end
        raise Review, @op.quote["review_problem"]
      end
      pending = reader.pending_items
      if pending.any? { |item| @op.quote.fetch("pending_items")[item.id] != [item.amount, item.currency, item.proration] }
        raise Review, "New or changed invoice items appeared after confirmation. Review them in Stripe."
      end
      invoices = reader.subscription_invoices
      open = invoices.select { |invoice| %w[draft open uncollectible].include?(invoice.status) }
      open.each do |invoice|
        reader.verify_invoice!(invoice)
        unless @op.quote.fetch("open_invoices").include?(invoice.id)
          raise Review, "A new open invoice appeared. Review it before settlement."
        end
      end
      pending.each { |item| @api.invoice_items.delete(item.id) }
      open.each do |invoice|
        # Finalizing with auto_advance false does not start collection.
        # Processing debits can still succeed: preserve the invoice until
        # the payment actually settles instead of voiding it underneath it.
        invoice = @api.invoices.finalize_invoice(invoice.id, { auto_advance: false }, key("finalize-#{invoice.id}")) if invoice.status == "draft"
        next if invoice.status == "paid"
        if invoice.amount_paid.to_i.positive?
          raise Review, "This partially paid invoice needs review before voiding."
        end
        if payment_in_flight?(invoice)
          @api.invoices.update(invoice.id, { auto_advance: false }, key("pause-#{invoice.id}")) if invoice.auto_advance
          @waiting = true
        elsif invoice.status != "void"
          @api.invoices.void_invoice(invoice.id, {}, key("void-#{invoice.id}"))
        end
      end
      # A pending bank debit is already attached to a specific invoice; it
      # cannot be swept into the owner's next Checkout.
      @op.update!(cleared_at: Time.current) unless @op.cleared_at
    end

    def payment_in_flight?(invoice)
      @api.invoice_payments.list(invoice: invoice.id, limit: 100).auto_paging_each.any? do |payment|
        next false unless payment.status == "open"
        next true unless payment.payment.type == "payment_intent"
        id = payment.payment.payment_intent
        intent = @api.payment_intents.retrieve(id)
        %w[processing succeeded requires_capture].include?(intent.status)
      end
    end

    def settle_payment!(reader)
      return pending("An invoice payment is still processing.") if @waiting
      q = @op.quote
      raise Review, q["review_problem"] if q["review_problem"]
      if q["invoice_id"].nil?
        raise Review, "The original invoice needs review." unless q.fetch("eligible_cents").zero?
        return finish
      end
      invoice = @api.invoices.retrieve(q.fetch("invoice_id"))
      reader.verify_invoice!(invoice)
      notes = @api.credit_notes.list(invoice: invoice.id, limit: 100).auto_paging_each.select do |note|
        note.metadata[:leverage_revocation] == @op.id
      end
      raise Review, "Stripe has multiple matching credit notes. Review them before continuing." if notes.size > 1
      return verify_note!(notes.first) if notes.one?
      raise Review, "The recorded credit note is missing in Stripe." if @op.credit_note_id
      unless invoice.status == "paid"
        return finish if %w[void uncollectible].include?(invoice.status) && q["waiting_for_payment"]
        return pending("The invoice has not settled.")
      end
      current = reader.funding(invoice, q.fetch("eligible_cents"))
      if !current.all? { |field, value| q[field] == value }
        raise Review, "The payment, destination or refundable amount changed. Review the settlement again."
      end
      return finish if q.fetch("amount_cents").zero?
      params = { invoice: invoice.id, amount: q.fetch("amount_cents"), reason: "order_change",
        metadata: { leverage_revocation: @op.id } }
      params[:refund_amount] = q.fetch("cash_cents") if q.fetch("cash_cents").positive?
      params[:credit_amount] = q.fetch("balance_cents") if q.fetch("balance_cents").positive?
      verify_note!(@api.credit_notes.create(params, key("credit-note")))
    end

    def verify_note!(note)
      q = @op.quote
      unless note.status == "issued" && note.amount == q.fetch("amount_cents") && note.currency == q.fetch("currency") &&
          note.invoice == q.fetch("invoice_id") && note.metadata[:leverage_revocation] == @op.id
        raise Review, "Review the credit note amount or status in Stripe."
      end
      @op.update!(credit_note_id: note.id)
      if q.fetch("balance_cents").positive?
        transaction = @api.customers.balance_transactions.retrieve(@op.customer_id, note.customer_balance_transaction)
        unless transaction.amount == -q.fetch("balance_cents") && transaction.currency == q.fetch("currency")
          raise Review, "Stripe has not confirmed the credit to the invoice balance."
        end
      end
      return finish if q.fetch("cash_cents").zero?
      raise Review, "Stripe did not identify a single original refund." unless Array(note.refunds).one?
      refund_id = note.refunds.first.refund
      refund = @api.refunds.retrieve(refund_id)
      unless refund.charge == q["charge_id"] && refund.amount == q.fetch("cash_cents") && refund.currency == q.fetch("currency")
        raise Review, "The refund destination or amount needs review in Stripe."
      end
      @op.update!(refund_id: refund.id)
      case refund.status
      when "succeeded" then finish
      when "failed", "canceled"
        @op.update!(status: "failed", available_at: nil, problem: "The original refund failed. Review the credit note and refund in Stripe.")
        @op.record_activity("refund_failed")
      else pending("Stripe is processing the refund.")
      end
    end

    def key(step) = { idempotency_key: "revocation-#{@op.id}-#{step}" }

    def pending(message)
      @op.update!(status: "pending", problem: message, available_at: 5.minutes.from_now)
      @op.record_activity("refund_pending")
    end

    def finish
      @op.update!(status: "succeeded", available_at: nil, problem: nil)
      @op.record_activity("refund_succeeded") if @op.quote.fetch("amount_cents").positive?
    end
  end
end
