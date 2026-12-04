# Receives Stripe's events (ADR 0023). The signature is checked over the raw
# body with the endpoint's signing secret and Stripe's timestamp tolerance,
# and an event from the other Stripe environment is refused. The body is
# never logged.
class StripeWebhooksController < ActionController::API
  wrap_parameters false

  def create
    return head :service_unavailable unless Billing.keys_configured?

    event = Stripe::Webhook.construct_event(request.raw_post, request.headers["Stripe-Signature"].to_s,
      Billing.webhook_secret)
    return head :bad_request unless event.livemode == Billing.livemode?

    # Settlement notifications can outlive every offered Price.
    unless Billing.configured? || Billing::Webhook.settlement_event?(event.type)
      return head :service_unavailable
    end
    Billing::Webhook.handle(event)
    head :ok
  rescue Stripe::SignatureVerificationError, JSON::ParserError
    head :bad_request
  rescue Stripe::StripeError => error
    # Stripe delivers the event again later.
    Rails.logger.warn("Stripe event not handled (#{error.class.name}, request #{error.request_id || 'none'})")
    head :service_unavailable
  rescue ActiveRecord::RecordNotUnique
    # A conflict while handling rolled the event back; Stripe delivers it again.
    Rails.logger.warn("Stripe event not handled (record conflict)")
    head :service_unavailable
  end
end
