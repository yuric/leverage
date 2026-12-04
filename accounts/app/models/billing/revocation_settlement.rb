module Billing
  # Only the reviewed subscription's items and invoices are touched.
  # Issue the credit note and its refund as one Stripe operation. Its
  # metadata is searchable on the invoice even after key expiration.
  class RevocationSettlement
    Review = RevocationQuote::Review

    attr_reader :evidence

    def initialize(operation)
      @op = operation
      @evidence = {}
      @api = Billing.settlement_client.v1
    end

    def run
      return unless @op.livemode == Billing.livemode?
      cancel! unless @op.revoked_at
      @op.reload
      if @externally_ended && @op.cleared_at
        @op.with_lock { confirm_settled_sources(@externally_ended) }
      end
      return unless @op.revoked_at

      remote = @api.subscriptions.retrieve(@op.subscription_id)
      reader = RevocationQuote.new(remote, @op.customer_id, expected_id: @op.subscription_id)
      @op.with_lock { settle_items!(reader) }
      with_account_and_operation { settle_payment!(reader) }
    end

    private

    # Keep the deletion and billing locks in the same order.
    def with_account_and_operation(&block)
      @op.class.transaction do
        User.lock.find_by(id: @op.user_id) if @op.user_id
        @op.with_lock(&block)
      end
    end

    def cancel!
      first_write = false
      ready = with_account_and_operation do
        next false if @op.revoked_at
        remote = @api.subscriptions.retrieve(@op.subscription_id, { expand: Sync::EXPAND })
        reader = RevocationQuote.new(remote, @op.customer_id, expected_id: @op.subscription_id)
        if remote.status == "canceled"
          if remote.cancellation_details&.comment == @op.id
            record_cancellation!(remote)
          else
            Sync.apply!(remote)
            @externally_ended = reader
            clear = reader.pending_items.empty? && reader.subscription_invoices.none? { |inv| %w[draft open].include?(inv.status) }
            @op.update!(status: "needs_review", cleared_at: clear ? Time.current : nil, available_at: nil,
              problem: "Stripe reports this subscription already ended without the revocation reference. Review its settlement.")
          end
          next false
        end
        unless @op.reviewed_at >= SubscriptionRevocation::TTL.ago && reader.quote(at: @op.reviewed_at.to_i) == @op.quote
          raise Review, "The reviewed terms changed or expired. Review the subscription again."
        end
        first_write = @op.cancel_write_started == false
        # Commit before sending DELETE. The operation advisory lock spans
        # both transactions, and all customer writes see the durable guard.
        @op.update!(cancel_write_started: true, cleared_at: nil)
        true
      end
      return unless ready

      begin
        remote = @api.subscriptions.cancel(@op.subscription_id, { invoice_now: false, prorate: false,
          cancellation_details: { comment: @op.id }, expand: Sync::EXPAND })
      rescue Stripe::PermissionError, Stripe::AuthenticationError, Stripe::InvalidRequestError
        # Stripe definitively rejected this attempt. A previous lost
        # response, if any, must still be reconciled against the marker.
        @op.update!(cancel_write_started: false) if first_write
        raise
      end
      with_account_and_operation { record_cancellation!(remote) }
    end

    def record_cancellation!(remote)
      raise Review, "Stripe did not confirm cancellation." unless remote.id == @op.subscription_id &&
        remote.status == "canceled" && remote.ended_at
      Sync.apply!(remote, actor: "admin", actor_id: @op.actor_id, source: @op.id)
      @op.update!(revoked_at: Time.zone.at(remote.ended_at), available_at: Time.current)
      @op.record_activity("revoked")
    end

    def settle_items!(reader)
      if @op.quote["review_problem"]
        if reader.pending_items.empty? && reader.subscription_invoices.none? { |inv| %w[draft open].include?(inv.status) }
          @op.update!(cleared_at: Time.current) unless @op.cleared_at
        end
        return
      end
      pending = reader.pending_items
      if pending.any? { |item| @op.quote.fetch("pending_items")[item.id] != [item.amount, item.currency, item.proration] }
        raise Review, "New or changed invoice items appeared after confirmation. Review them in Stripe."
      end
      invoices = reader.subscription_invoices
      open = invoices.select { |invoice| %w[draft open uncollectible].include?(invoice.status) }
      open.each do |invoice|
        reader.verify_invoice!(invoice)
        reviewed = @op.quote.fetch("open_invoices")[invoice.id]
        actual = reader.invoice_terms(invoice)
        unless reviewed && reviewed.except("status") == actual.except("status") &&
            (reviewed["status"] == actual["status"] || [reviewed["status"], actual["status"]] == %w[draft open])
          raise Review, "An open invoice changed. Review it before settlement."
        end
      end
      if !@op.cleared_at && (pending.any? || open.any?) && @op.quote["invoice_id"]
        source = invoices.find { |invoice| invoice.id == @op.quote["invoice_id"] }
        raise Review, "The source invoice is missing." unless source
        verify_funding!(reader, source) if source.status == "paid"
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
        %w[processing succeeded requires_capture requires_action requires_confirmation].include?(intent.status)
      end
    end

    def settle_payment!(reader)
      return pending("An invoice payment is still processing.") if @waiting
      q = @op.quote
      if q["review_problem"]
        return if @op.cleared_at && confirm_settled_sources(reader)
        raise Review, q.fetch("review_problem")
      end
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
      return verify_note!(notes.first, reader) if notes.one?
      raise Review, "The recorded credit note is missing in Stripe." if @op.credit_note_id
      unless invoice.status == "paid"
        return finish if %w[void uncollectible].include?(invoice.status) && q["waiting_for_payment"]
        return pending("The invoice has not settled.")
      end
      verify_funding!(reader, invoice)
      return finish if q.fetch("amount_cents").zero?
      params = { invoice: invoice.id, amount: q.fetch("amount_cents"), reason: "order_change",
        metadata: { leverage_revocation: @op.id } }
      params[:refund_amount] = q.fetch("cash_cents") if q.fetch("cash_cents").positive?
      params[:credit_amount] = q.fetch("balance_cents") if q.fetch("balance_cents").positive?
      step = ["credit-note", q["settlement_revision"]].compact.join("-")
      verify_note!(@api.credit_notes.create(params, key(step)), reader)
    end

    def confirm_settled_sources(reader)
      proof = reader.settled_sources
      return false unless proof
      @op.update!(quote: @op.quote.merge("settled_sources" => proof), status: "succeeded", available_at: nil,
        problem: "Stripe confirms that no original funds remain to be returned for this subscription.")
      true
    end

    def verify_funding!(reader, invoice, excluding_note: nil)
      q = @op.quote
      current = reader.funding(invoice, q.fetch("eligible_cents"), excluding_note: excluding_note)
      unless @op.same_funding?(current)
        raise Review, "The payment, destination or refundable amount changed. Review the settlement again."
      end
    end

    def verify_note!(note, reader)
      q = @op.quote
      unless note.status == "issued" && note.amount == q.fetch("amount_cents") && note.currency == q.fetch("currency") &&
          note.invoice == q.fetch("invoice_id") && note.metadata[:leverage_revocation] == @op.id
        raise Review, "Review the credit note amount or status in Stripe."
      end
      evidence[:credit_note_id] = note.id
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
      verify_refund!(refund)
      if q["retry_from"]
        unless %w[failed canceled].include?(refund.status)
          raise Review, "The original refund may have succeeded. Review its outcome before retrying."
        end
        refund = replacement_refund!(reader, note)
        verify_refund!(refund)
      end
      evidence[:refund_id] = refund.id
      @op.update!(refund_id: refund.id)
      reader.check_disputes!(@api.charges.retrieve(refund.charge))
      case refund.status
      when "succeeded" then finish
      when "failed", "canceled"
        @op.update!(status: "failed", available_at: nil, problem: "The original refund failed. Review the credit note and refund in Stripe.")
        @op.record_activity("refund_failed")
      else pending("Stripe is processing the refund.")
      end
    end

    def verify_refund!(refund)
      q = @op.quote
      unless refund.charge == q["charge_id"] && refund.amount == q.fetch("cash_cents") && refund.currency == q.fetch("currency")
        raise Review, "The refund destination or amount needs review in Stripe."
      end
    end

    # Keep the original credit note (its balance credit is final). A
    # separately approved retry moves only failed cash, to the same charge.
    # The predecessor identifies the retry after Stripe forgets its key.
    def replacement_refund!(reader, note)
      q = @op.quote
      prior = q.fetch("retry_from")
      replacements = @api.refunds.list(charge: q.fetch("charge_id"), limit: 100).auto_paging_each.select do |r|
        r.metadata&.[](:leverage_revocation) == @op.id && r.metadata[:replaces_refund] == prior
      end
      raise Review, "Several replacement refunds need review." if replacements.many?
      return replacements.first if replacements.one?

      failed = @api.refunds.retrieve(prior)
      verify_refund!(failed)
      raise Review, "The previous refund has not failed." unless %w[failed canceled].include?(failed.status)
      verify_funding!(reader, @api.invoices.retrieve(note.invoice), excluding_note: note.id)
      @api.refunds.create({ charge: q.fetch("charge_id"), amount: q.fetch("cash_cents"),
        metadata: { leverage_revocation: @op.id, credit_note: note.id, replaces_refund: prior } }, key("replace-#{prior}"))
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
