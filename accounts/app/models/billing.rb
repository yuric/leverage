# The subscription service's configuration (ADR 0023, FR-021). The Stripe
# secret key and webhook signing secret come from the environment, which the
# web task fills from Secrets Manager; the plans and their Prices are rows
# of the plans table, which an admin edits (Plan). Without both secrets, an
# offered plan, and a Price for every offered plan, billing is off: the
# account service keeps working and the billing calls answer 503.
module Billing
  PAYMENT_DUE_DAYS = 14

  class NotConfigured < StandardError; end

  class << self
    def secret_key = ENV["STRIPE_SECRET_KEY"].presence
    def webhook_secret = ENV["STRIPE_WEBHOOK_SECRET"].presence

    # The Price of an offered plan; nil for an unknown or retired one, which
    # callers refuse first.
    def price_for(key) = key.is_a?(String) ? Plan.offered.where(key: key).pick(:stripe_price_id) : nil

    # The key of the plan whose current or former Price this is, else nil.
    def plan_for_price(price_id) = Plan.key_for_price(price_id)
    def portal_configuration = ENV["STRIPE_PORTAL_CONFIGURATION"].presence

    # Whether the service can reach Stripe at all: an admin can then set a
    # plan's Price, which billing needs before it turns on.
    def keys_configured?
      secret_key.present? && webhook_secret.present?
    end

    def configured?
      keys_configured? && Plan.billable?
    end

    # The Stripe environment follows the key: a live key is live mode, any
    # other (a sandbox or test key) is not.
    def livemode?
      secret_key.to_s.start_with?("sk_live_", "rk_live_")
    end

    def client
      raise NotConfigured unless configured?

      stripe_client
    end

    # The client for reading a Price an admin enters, which works before
    # every offered plan has one.
    def stripe_client
      raise NotConfigured unless keys_configured?

      key = secret_key
      @mutex.synchronize do
        @client = nil unless @client_key == key
        @client_key = key
        @client ||= Stripe::StripeClient.new(key)
      end
    end

    # Where Stripe's pages send the browser back: a fixed page on the
    # account host.
    def return_url
      Rails.application.routes.url_helpers.subscription_return_url(**Rails.application.config.action_mailer.default_url_options)
    end
  end

  @mutex = Mutex.new
end
