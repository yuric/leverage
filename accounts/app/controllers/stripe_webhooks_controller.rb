# Receives Stripe's events (ADR 0023). The signature is checked over the raw
# body with the endpoint's signing secret and Stripe's timestamp tolerance,
# and an event from the other Stripe environment is refused. The body is
# never logged.
class StripeWebhooksController < ActionController::API
  wrap_parameters false

  def create
    return head :service_unavailable unless Billing.configured?

    event = Stripe::Webhook.construct_event(request.raw_post, request.headers["Stripe-Signature"].to_s,
      Billing.webhook_secret)
    return head :bad_request unless event.livemode == Billing.livemode?

    Billing::Webhook.handle(event)
    head :ok
  rescue Stripe::SignatureVerificationError, JSON::ParserError
    head :bad_request
  rescue Stripe::StripeError => error
    # Stripe delivers the event again later.
    Rails.logger.warn("Stripe event not handled (#{error.class.name}, request #{error.request_id || 'none'})")
    head :service_unavailable
  rescue Billing::Sync::Stale
    # The event's id was rolled back with its handling; Stripe delivers it
    # again later.
    Rails.logger.warn("Stripe event not handled (the subscription kept changing)")
    head :service_unavailable
  end
end
