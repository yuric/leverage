module Billing
  # The owner's receipts (FR-012, FR-013): the paid invoices of the bound
  # Customer, read from Stripe when the app asks and never stored (ADR
  # 0023). Each has its Stripe-hosted page, which View opens.
  module Receipts
    LIMIT = 24

    class << self
      # Newest first. Empty when no Customer is bound yet.
      def for(user)
        customer = StripeCustomer.for(user)
        return [] unless customer

        invoices = Billing.client.v1.invoices.list({ customer: customer.customer_id, status: "paid", limit: LIMIT })
        invoices.data.filter_map { |invoice| receipt(invoice) }
      end

      private

      def receipt(invoice)
        return unless invoice.hosted_invoice_url

        paid_at = invoice.status_transitions&.paid_at || invoice.created
        { id: invoice.id, paid_on: Time.zone.at(paid_at).utc.iso8601, amount_cents: invoice.amount_paid,
          currency: invoice.currency, plan: plan_of(invoice), url: invoice.hosted_invoice_url, pdf_url: invoice.invoice_pdf }
      end

      # The plan of the invoice's subscription line. Stripe lists prorations
      # first, so a line that is not a proration wins.
      def plan_of(invoice)
        lines = invoice.lines&.data || []
        plans = lines.map do |line|
          details = line.parent.respond_to?(:subscription_item_details) ? line.parent.subscription_item_details : nil
          [details&.proration == true, Billing.plan_for_price(line.pricing&.price_details&.price)]
        end
        (plans.find { |proration, plan| !proration && plan } || plans.find { |_, plan| plan })&.last
      end
    end
  end
end
