module Billing
  # Preview removal of the current quantity for discounts, taxes and rounding.
  # Reconstruct funding only from the invoice for this service period.
  class RevocationQuote
    class Review < StandardError; end

    attr_reader :api, :subscription, :customer_id, :currency

    def initialize(subscription, customer_id, expected_id:)
      @api = Billing.settlement_client.v1
      @subscription = subscription
      @customer_id = customer_id
      @currency = subscription.currency
      unless subscription.id == expected_id && stripe_id(subscription.customer) == customer_id
        raise Review, "The Stripe customer or subscription binding changed."
      end
    end

    def self.for(user, at:)
      binding = StripeCustomer.for(user)
      row = Subscription.for(user)
      raise Review, "There is no bound subscription to revoke." unless binding && row&.ongoing?
      remote = Billing.settlement_client.v1.subscriptions.retrieve(row.stripe_subscription_id, { expand: Sync::EXPAND })
      reader = new(remote, binding.customer_id, expected_id: row.stripe_subscription_id)
      unless Subscription::ONGOING.include?(remote.status)
        Sync.apply!(remote)
        raise Review, "The subscription already ended."
      end
      reader.quote(at: at)
    end

    def quote(at:)
      items = subscription.items
      raise Review, "Review this subscription’s service periods in Stripe." if items.has_more || items.data.length != 1
      item = items.data.first
      unless item.current_period_end && item.price&.id && currency.present?
        raise Review, "Stripe did not identify the price, currency and service period."
      end
      unless at < item.current_period_end && Time.current.to_i < item.current_period_end
        raise Review, "The service period ended. Refresh the subscription and review it again."
      end
      terms = { "effective_at" => at, "subscription_id" => subscription.id, "customer_id" => customer_id, "status" => subscription.status,
        "price" => item.price.id, "quantity" => item.quantity, "period_end" => item.current_period_end,
        "period_start" => item.current_period_start, "cancel_at" => subscription.cancel_at,
        "ending" => subscription.cancel_at_period_end, "currency" => currency }
      pending = pending_items
      invoices = subscription_invoices
      open = invoices.select { |inv| %w[draft open uncollectible].include?(inv.status) }
      terms.merge!("pending_items" => pending.index_by(&:id).transform_values { |i| [i.amount, i.currency, i.proration] },
        "open_invoices" => open.index_by(&:id).transform_values { |inv| invoice_terms(inv) })
      # On Endive, cancel_now ignores proration_date. A read-only preview
      # reducing this item to zero actually prices the unused quantity at
      # the reviewed second, including when renewal is already off.
      unless item.quantity.is_a?(Integer) && item.quantity.positive? && item.price.recurring&.usage_type != "metered"
        raise Review, "Review the subscription’s metered or unverified quantity."
      end
      preview = api.invoices.create_preview(customer: customer_id, subscription: subscription.id,
        subscription_details: { items: [{ id: item.id, quantity: 0 }], proration_behavior: "create_prorations", proration_date: at })
      raise Review, "The preview uses another currency." unless preview.currency == currency
      lines = invoice_lines(preview).select { |line| belongs?(line) }
      # A renewing subscription also previews the next term at zero units.
      # Ignore only this empty next-period row. Every current-period
      # proration, including all pending plan changes, stays in the quote.
      lines.reject! do |line|
        parent = details(line)
        !parent.proration && parent.subscription_item == item.id && line[:quantity] == 0 &&
          line.period&.start == item.current_period_end && net(line).zero?
      end
      pending_ids = pending.map(&:id)
      quoted_ids = lines.filter_map { |line| details(line)&.invoice_item }
      if lines.none? { |line| !pending_ids.include?(details(line)&.invoice_item) } && subscription.status != "trialing"
        raise Review, "Stripe did not identify the unused service on the cancellation preview."
      end
      unless (pending_ids - quoted_ids).empty? && lines.all? { |line| details(line)&.proration }
        raise Review, "Review the subscription’s unbilled invoice items before settlement."
      end
      eligible = [-lines.sum { |line| net(line) }, 0].max
      adjustment = lines.select { |line| pending_ids.include?(details(line)&.invoice_item) }.sum { |line| net(line) }
      terms["adjustment_cents"] = adjustment
      current = invoices.select do |inv|
        next false unless %w[paid open draft uncollectible].include?(inv.status)
        invoice_lines(inv).any? do |line|
          base_charge = !details(line)&.proration || (inv.billing_reason == "subscription_create" && line.amount.to_i.positive?)
          belongs?(line) && base_charge && line.period&.end == item.current_period_end &&
            (!item.current_period_start || line.period.start == item.current_period_start)
        end
      end
      open.each do |inv|
        verify_invoice!(inv)
        raise Review, "Review the partially paid invoice before settlement." if inv.amount_paid.to_i.positive?
      end
      if eligible.zero?
        terms.merge(empty_funding, "eligible_cents" => 0)
      elsif current.one?
        invoice = current.first
        terms["invoice_id"] = invoice.id
        verify_invoice!(invoice)
        other_paid = (invoices - [invoice]).any? do |other|
          other.status == "paid" && invoice_lines(other).any? { |line| belongs?(line) && line.period&.end == item.current_period_end }
        end
        raise Review, "Several invoices contributed funds to this period. Review the original payments." if other_paid
        # Classic billing may credit the current (complimentary) price
        # even though the higher price was never billed. Bound the preview
        # by unused service actually invoiced and changes still pending.
        billed = invoice_lines(invoice).select { |line| line.period&.end == item.current_period_end }
        unbilled = lines.select { |line| pending_ids.include?(details(line)&.invoice_item) }
        funded_unused = (billed + unbilled).sum { |line| unused_value(line, at) }.round
        terms["eligible_cents"] = [eligible, [funded_unused - adjustment, 0].max].min
        terms.merge(funding(invoice, terms.fetch("eligible_cents")))
      else
        raise Review, "Stripe must identify the invoice that funded this service period."
      end
    rescue Stripe::PermissionError
      raise unless terms&.key?("pending_items")
      terms.merge(empty_funding, "destination" => "Needs review",
        "review_problem" => "The Stripe key cannot verify the original invoice or payment. Check its restricted permissions.")
    rescue Review => error
      raise unless terms&.key?("pending_items")
      terms.merge(empty_funding, "destination" => "Needs review", "review_problem" => error.message, "charge_id" => @charge_id)
    end

    # Called again after cancellation. The original unused amount is fixed
    # at revocation. New refunds, payments and disputes still change funding.
    def funding(invoice, eligible, excluding_note: nil)
      verify_invoice!(invoice)
      base = empty_funding.merge("invoice_id" => invoice.id)
      return base.merge("waiting_for_payment" => true) unless invoice.status == "paid"
      raise Review, "The invoice has an outstanding amount." unless invoice.amount_remaining == 0

      payments = all(api.invoice_payments.list(invoice: invoice.id, limit: 100))
        .select { |p| p.status == "paid" && p.amount_paid.to_i.positive? }
      cash = payments.sum(&:amount_paid)
      balance = applied_balance(invoice)
      if invoice.total == 0 && cash.zero? && balance.zero?
        raise Review, "Verify the earlier payment behind this zero-total invoice." if eligible.positive?
        return base
      end
      unless payments.size <= 1 && cash + balance == invoice.total && invoice.total.to_i.positive?
        raise Review, "Review the invoice’s partial payments or multiple payment sources."
      end
      charge = payments.first && original_charge(payments.first, invoice)
      @charge_id = charge&.id
      check_disputes!(charge) if charge
      if charge && (charge.amount_captured != cash || charge.currency != currency ||
          stripe_id(charge.customer) != customer_id || !charge.paid)
        raise Review, "Review the original payment and any dispute in Stripe."
      end

      refunds = charge ? all(api.refunds.list(charge: charge.id, limit: 100)) : []
      refunds.reject! { |r| %w[failed canceled].include?(r.status) }
      raise Review, "An earlier refund has not settled yet." unless refunds.all? { |r| r.status == "succeeded" }
      notes = all(api.credit_notes.list(invoice: invoice.id, limit: 100)).reject { |n| n.status == "void" || n.id == excluding_note }
      linked = notes.flat_map { |n| Array(n.refunds).map { |r| stripe_id(r.refund) } }
      prior_cash = refunds.sum(&:amount)
      if charge && prior_cash < charge.amount_refunded.to_i
        raise Review, "Stripe’s charge and refund totals have not settled."
      end
      prior = notes.sum(&:amount) + refunds.reject { |r| linked.include?(r.id) }.sum(&:amount)
      prior_balance = notes.sum do |note|
        next 0 unless note.customer_balance_transaction
        -api.customers.balance_transactions.retrieve(customer_id, note.customer_balance_transaction).amount
      end
      amount = [[eligible - prior, invoice.total - prior].min, 0].max
      cash_left = [cash - prior_cash, 0].max
      balance_left = [balance - prior_balance, 0].max
      raise Review, "The remaining funds do not cover this return." if amount > cash_left + balance_left
      # Preserve the original funding mix, then respect each source's
      # remaining capacity after prior refunds.
      cash_return = Rational(amount * cash, invoice.total).round.clamp([amount - balance_left, 0].max, [amount, cash_left].min)
      balance_return = amount - cash_return
      destination = []
      destination << payment_label(charge) if cash_return.positive?
      destination << "Stripe invoice credit balance" if balance_return.positive?
      base.merge("amount_cents" => amount, "cash_cents" => cash_return, "balance_cents" => balance_return,
        "charge_id" => charge&.id, "destination" => destination.presence&.join(" and ") || "No refund",
        "previous_cents" => prior)
    end

    # A missing service-period quote cannot authorize a guessed refund.
    # An operator can still establish that nothing remains owed when all
    # invoices are closed and each original source is demonstrably whole.
    # Return the provider IDs that can later signal a reversal of that proof.
    def settled_sources
      invoices = subscription_invoices
      return if invoices.empty? || pending_items.any?
      evidence = { "refunds" => [], "credit_notes" => [] }
      invoices.each do |invoice|
        return unless %w[paid void].include?(invoice.status)
        verify_invoice!(invoice)
        payments = all(api.invoice_payments.list(invoice: invoice.id, limit: 100))
        return if payments.any? { |payment| payment.status == "open" }
        paid = payments.select { |payment| payment.status == "paid" && payment.amount_paid.to_i.positive? }
        cash = paid.sum(&:amount_paid)
        balance = applied_balance(invoice)
        return if balance.negative?
        if paid.empty? && balance.zero?
          return unless invoice.amount_paid == 0 && (invoice.status == "void" ||
            (invoice.total == 0 && no_new_funds?(invoice, invoices)))
          next
        end
        return unless invoice.status == "paid" && invoice.amount_remaining == 0 && cash + balance == invoice.total
        paid.each do |payment|
          charge = original_charge(payment, invoice)
          return unless charge.paid && charge.currency == currency && stripe_id(charge.customer) == customer_id &&
            charge.amount_captured == payment.amount_paid && charge.amount_refunded == charge.amount_captured
          check_disputes!(charge)
          refunds = all(api.refunds.list(charge: charge.id, limit: 100)).select { |refund| refund.status == "succeeded" }
          return unless refunds.all? { |refund| refund.charge == charge.id && refund.currency == currency } &&
            refunds.sum(&:amount) == payment.amount_paid
          evidence.fetch("refunds").concat(refunds.map(&:id))
        end
        next if balance.zero?
        notes = all(api.credit_notes.list(invoice: invoice.id, limit: 100)).select do |note|
          note.status == "issued" && note.invoice == invoice.id && note.currency == currency && note.customer_balance_transaction
        end
        returned = notes.sum do |note|
          transaction = api.customers.balance_transactions.retrieve(customer_id, note.customer_balance_transaction)
          return unless transaction.type == "credit_note" && transaction.credit_note == note.id &&
            stripe_id(transaction.customer) == customer_id && transaction.currency == currency && transaction.amount.negative?
          -transaction.amount
        end
        return unless returned == balance
        evidence.fetch("credit_notes").concat(notes.map(&:id))
      end
      evidence
    end

    def check_disputes!(charge)
      return unless charge.disputed
      disputes = all(api.disputes.list(charge: charge.id, limit: 100))
      unless disputes.any? && disputes.all? { |d| d.charge == charge.id && %w[won warning_closed prevented].include?(d.status) }
        raise Review, "Review the original payment dispute in Stripe before continuing."
      end
    end

    def invoice_terms(invoice)
      { "amount_due" => invoice.amount_due, "paid" => invoice.amount_paid, "remaining" => invoice.amount_remaining,
        "currency" => invoice.currency, "status" => invoice.status }
    end

    def pending_items
      all(api.invoice_items.list(customer: customer_id, pending: true, limit: 100)).select do |item|
        stripe_id(item.parent&.subscription_details&.subscription) == subscription.id && item.invoice.nil?
      end
    end

    def subscription_invoices
      all(api.invoices.list(customer: customer_id, subscription: subscription.id, limit: 100)).select do |inv|
        stripe_id(inv.customer) == customer_id && stripe_id(inv.parent&.subscription_details&.subscription) == subscription.id
      end
    end

    def verify_invoice!(inv)
      unless stripe_id(inv.customer) == customer_id && stripe_id(inv.parent&.subscription_details&.subscription) == subscription.id &&
          inv.currency == currency && invoice_lines(inv).any? && invoice_lines(inv).all? { |line| belongs?(line) }
        raise Review, "The invoice includes other or unverifiable charges."
      end
    end

    private

    def empty_funding
      { "amount_cents" => 0, "cash_cents" => 0, "balance_cents" => 0, "destination" => "No refund" }
    end

    def invoice_lines(invoice)
      @lines ||= {}
      raise Review, "Stripe did not provide the invoice lines." unless invoice.lines&.data
      @lines[invoice.id] ||= if invoice.lines.has_more
        all(api.invoices.line_items.list(invoice.id, limit: 100))
      else
        invoice.lines.data
      end
    end

    def unused_value(line, at)
      start = line.period&.start
      finish = line.period&.end
      unless start.is_a?(Integer) && finish.is_a?(Integer) && finish > start
        raise Review, "The invoice did not identify the period of paid service."
      end
      net(line) * Rational((finish - at).clamp(0, finish - start), finish - start)
    end

    def net(line)
      unless line.currency == currency && line.amount.is_a?(Integer) &&
          Array(line.taxes).all? { |tax| %w[inclusive exclusive].include?(tax.tax_behavior) }
        raise Review, "Review the currency or tax on the cancellation preview."
      end
      line.amount - Array(line.discount_amounts).sum(&:amount) +
        Array(line.taxes).select { |tax| tax.tax_behavior == "exclusive" }.sum(&:amount)
    end

    # A zero-total invoice can use value from a prior paid invoice.
    # Only explicit references to the other invoices checked above can
    # explain such credits. Discounts reducing every line to zero are
    # independently conclusive.
    def no_new_funds?(invoice, invoices)
      lines = invoice_lines(invoice)
      return true if lines.all? { |line| net(line).zero? }
      return false unless lines.sum { |line| net(line) }.zero?
      credits = lines.select { |line| net(line).negative? }
      credits.any? && credits.all? do |line|
        original_id = details(line)&.proration_details&.credited_items&.invoice
        invoices.any? { |source| source.id != invoice.id && source.id == original_id && source.status == "paid" && source.total.to_i.positive? }
      end
    end

    def original_charge(payment, invoice)
      raise Review, "The invoice payment does not match the invoice." unless stripe_id(payment.invoice) == invoice.id &&
        payment.currency == currency
      id = case payment.payment.type
      when "charge" then stripe_id(payment.payment.charge)
      when "payment_intent"
        intent = api.payment_intents.retrieve(stripe_id(payment.payment.payment_intent))
        stripe_id(intent.latest_charge) if intent.status == "succeeded"
      end
      raise Review, "Stripe did not identify a refundable original charge." unless id
      api.charges.retrieve(id)
    end

    def applied_balance(invoice)
      return 0 if invoice.starting_balance == 0 && invoice.ending_balance == 0
      transactions = all(api.customers.balance_transactions.list(customer_id, limit: 100))
      transactions.select { |t| stripe_id(t.invoice) == invoice.id && t.currency == currency &&
        %w[applied_to_invoice unapplied_from_invoice].include?(t.type) }.sum(&:amount)
    end

    def payment_label(charge)
      method = charge.payment_method_details
      raise Review, "Stripe did not identify the refund destination." unless method&.type
      return "Original #{method.type.tr('_', ' ')} payment method" unless method.type == "card"
      raise Review, "Stripe did not identify the original card." unless method.card&.last4.to_s.match?(/\A\d{4}\z/)
      "#{method.card.brand.capitalize} ending #{method.card.last4}"
    end

    def stripe_id(value) = value.is_a?(String) ? value : value&.id
    def all(list) = list.auto_paging_each.to_a
    def details(line) = line.parent&.subscription_item_details || line.parent&.invoice_item_details
    def belongs?(line) = stripe_id(details(line)&.subscription) == subscription.id
  end
end
