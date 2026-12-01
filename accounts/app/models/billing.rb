# The subscription service's configuration (ADR 0023, FR-021). The Stripe
# secret key and webhook signing secret come from the environment, which the
# web task fills from Secrets Manager; the Price of each plan comes from
# plain configuration. Without all five values billing is off: the account
# service keeps working and the billing calls answer 503.
module Billing
  PLANS = %w[starter plus pro].freeze
  PAYMENT_DUE_DAYS = 14

  class NotConfigured < StandardError; end

  class << self
    def secret_key = ENV["STRIPE_SECRET_KEY"].presence
    def webhook_secret = ENV["STRIPE_WEBHOOK_SECRET"].presence

    def price_ids
      PLANS.index_with { |plan| ENV["STRIPE_PRICE_#{plan.upcase}"].presence }
    end

    def price_for(plan) = price_ids.fetch(plan)
    def plan_for_price(price_id) = price_id && price_ids.key(price_id)
    def portal_configuration = ENV["STRIPE_PORTAL_CONFIGURATION"].presence

    def configured?
      secret_key.present? && webhook_secret.present? && price_ids.values.all?
    end

    # The Stripe environment follows the key: a live key is live mode, any
    # other (a sandbox or test key) is not.
    def livemode?
      secret_key.to_s.start_with?("sk_live_", "rk_live_")
    end

    def client
      raise NotConfigured unless configured?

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
