module Billing
  # Handles one verified Stripe event (ADR 0023). The event id is recorded
  # in the same transaction as its handling: a repeated id does nothing, and
  # a failure rolls the record back so Stripe's next delivery handles it.
  module Webhook
    HANDLED = %w[
      checkout.session.completed checkout.session.expired
      customer.subscription.created customer.subscription.updated customer.subscription.deleted
      invoice.paid invoice.voided invoice.payment_failed customer.updated
      refund.created refund.updated refund.failed charge.dispute.created charge.dispute.updated charge.dispute.closed
      credit_note.created credit_note.updated credit_note.voided
    ].freeze

    def self.settlement_event?(type)
      type == "customer.subscription.deleted" || type.start_with?("refund.", "charge.dispute.", "credit_note.")
    end

    # Returns :handled or :duplicate. Only the event id's insert may answer
    # :duplicate; a unique violation inside handling propagates and rolls
    # the record back, so Stripe delivers the event again.
    def self.handle(event)
      ActiveRecord::Base.transaction(requires_new: true) do
        begin
          StripeEvent.transaction(requires_new: true) do
            StripeEvent.create!(id: event.id, event_type: event.type, livemode: event.livemode, created_at: Time.current)
          end
        rescue ActiveRecord::RecordNotUnique
          next :duplicate
        end
        dispatch(event) if HANDLED.include?(event.type)
        :handled
      end
    end

    def self.dispatch(event)
      object_id = event.data.object.id
      case event.type
      when /\Acheckout\.session\./ then Sync.checkout_session!(object_id, event: event)
      when /\Acustomer\.subscription\./
        client = event.type == "customer.subscription.deleted" ? Billing.settlement_client : Billing.client
        Sync.subscription!(object_id, event: event, customer: event.data.object[:customer], client: client)
      when "invoice.payment_failed" then Sync.invoice!(object_id, failed_at: Time.zone.at(event.created), event: event)
      when "invoice.paid", "invoice.voided" then Sync.invoice!(object_id, event: event)
      when "customer.updated"
        Sync.customer_email!(event)
        Sync.customer!(object_id, event: event)
      end
      SubscriptionRevocation.wake(event) if event.type.start_with?("invoice.") || settlement_event?(event.type)
    end
    private_class_method :dispatch
  end
end
