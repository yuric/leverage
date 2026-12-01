# Stripe client defaults for the subscription service (ADR 0023). The gem
# pins its own API version. It logs nothing unless a log level is set, and
# none is: request bodies, Checkout and portal URLs never reach the logs.
Stripe.max_network_retries = 2
Stripe.open_timeout = 5
Stripe.read_timeout = 20
Stripe.enable_telemetry = false
Stripe.log_level = nil

# Stripe event bodies and Stripe page URLs are filtered from request logs.
Rails.application.config.filter_parameters += %i[data request url]
