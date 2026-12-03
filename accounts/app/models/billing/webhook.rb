module Billing
  # Handles one verified Stripe event (ADR 0023). The event id is recorded
  # in the same transaction as its handling: a repeated id does nothing, and
  # a failure rolls the record back so Stripe's next delivery handles it.
  module Webhook
    HANDLED = %w[
      checkout.session.completed checkout.session.expired
      customer.subscription.created customer.subscription.updated customer.subscription.deleted
      invoice.paid invoice.payment_failed customer.updated
    ].freeze

    # Returns :handled or :duplicate.
    def self.handle(event)
      ActiveRecord::Base.transaction(requires_new: true) do
        StripeEvent.create!(id: event.id, event_type: event.type, livemode: event.livemode, created_at: Time.current)
        dispatch(event) if HANDLED.include?(event.type)
      end
      :handled
    rescue ActiveRecord::RecordNotUnique
      :duplicate
    end

    def self.dispatch(event)
      object_id = event.data.object.id
      case event.type
      when /\Acheckout\.session\./ then Sync.checkout_session!(object_id)
      # The event names the subscription's Customer, which never changes;
      # the subscription itself is still read from Stripe.
      when /\Acustomer\.subscription\./ then Sync.subscription!(object_id, customer: event.data.object[:customer])
      when "invoice.payment_failed" then Sync.invoice!(object_id, failed_at: Time.zone.at(event.created))
      when "invoice.paid" then Sync.invoice!(object_id)
      when "customer.updated" then Sync.customer!(object_id)
      end
    end
    private_class_method :dispatch
  end
end
