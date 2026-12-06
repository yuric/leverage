# The subscription service's configuration (ADR 0023, FR-021). The Stripe
# secret key and webhook signing secret come from the environment, which the
# web task fills from Secrets Manager; the plans and their Prices are rows
# of the plans table, which an admin edits (Plan). Without both secrets, an
# offered plan, and a Price for every offered plan, billing is off: the
# account service keeps working and the billing calls answer 503.
module Billing
  PAYMENT_DUE_DAYS = 14
  ACCOUNT_CHECK_TTL = 10.minutes
  ACCOUNT_ID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  class NotConfigured < StandardError; end

  class << self
    def secret_key = ENV["STRIPE_SECRET_KEY"].presence
    def webhook_secret = ENV["STRIPE_WEBHOOK_SECRET"].presence

    # The Price of an offered plan; nil for an unknown or retired one, which
    # callers refuse first.
    def price_for(key) = key.is_a?(String) ? Plan.offered.where(key: key).pick(:stripe_price_id) : nil

    # The key of the plan whose current or former Price this is, else nil.
    def plan_for_price(price_id)
      return if price_id.blank?

      Plan.key_for_price(price_id) || Plan.key_for_price(RestoredSubscriptionPrice.source_for(price_id))
    end
    def portal_configuration = ENV["STRIPE_PORTAL_CONFIGURATION"].presence

    # The Stripe account (acct_…) the secret key is expected to belong to.
    # When set, account deletion relies on a list of subscriptions only
    # while the key's account is this one (expected_account?), and trusts
    # Stripe's answer that it holds no Customer only then: a key of another
    # account would make every Customer look missing. Unset, a list is
    # trusted and a missing Customer is not. Reading the account needs a
    # secret key, or a restricted key with the Accounts Read permission.
    def account_id = ENV["STRIPE_ACCOUNT_ID"].presence

    # Whether GET /v1/account names account_id for the key in use. A match
    # is kept for ACCOUNT_CHECK_TTL in this process, under a digest of the
    # key, so a rotated key reads again and the key itself is never kept.
    # A mismatch is not kept, and a failed read raises: each is read again
    # next time.
    def expected_account?
      expected = account_id
      return false unless expected

      digest = Digest::SHA256.hexdigest(secret_key.to_s)
      checked = @account_mutex.synchronize { @account_checks[digest] }
      return true if checked && checked[:id] == expected && checked[:at] > ACCOUNT_CHECK_TTL.ago

      found = client.v1.accounts.retrieve_current.id
      return false unless found == expected

      @account_mutex.synchronize { @account_checks[digest] = { id: found, at: Time.current } }
      true
    end

    # For tests: forget every account read kept by expected_account?.
    def forget_account_checks
      @account_mutex.synchronize { @account_checks.clear }
    end

    # Whether the service can reach Stripe at all: an admin can then set a
    # plan's Price, which billing needs before it turns on.
    def keys_configured?
      secret_key.present? && webhook_secret.present?
    end

    def configured?
      keys_configured? && Plan.billable?
    end

    # Whether the account may start a purchase: open or reopen a Checkout,
    # or change the plan from the app. BILLING_PURCHASE_ACCOUNTS unset or
    # empty lets every account, `none` lets none, and a comma-separated list
    # of account UUIDs lets only those. Any other value lets none.
    def purchase_allowed?(user)
      allowed, = purchase_gate
      allowed == :everyone || allowed.include?(user.id.to_s.downcase)
    end

    # Why BILLING_PURCHASE_ACCOUNTS is malformed, without its value; nil
    # when it is well formed.
    def purchase_gate_problem = purchase_gate.last

    # Logs one line at start when the setting is malformed.
    def log_purchase_gate(logger)
      problem = purchase_gate_problem
      logger.error("BILLING_PURCHASE_ACCOUNTS #{problem}, so no account may start a purchase") if problem
    end

    # [:everyone or the allowed ids, the problem or nil].
    def purchase_gate
      value = ENV["BILLING_PURCHASE_ACCOUNTS"].to_s.strip
      return [:everyone, nil] if value.empty?
      return [Set.new, nil] if value == "none"

      ids = value.split(",", -1).map { |item| item.strip.downcase }
      return [Set.new, "has an empty item"] if ids.any?(&:empty?)
      return [Set.new, "has an item that is not an account UUID"] unless ids.all? { |id| ACCOUNT_ID.match?(id) }

      [ids.to_set, nil]
    end
    private :purchase_gate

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

      settlement_client
    end

    # Pending refunds outlive changes to offered Prices. The worker only
    # calls Stripe; its task has no webhook signing secret.
    def settlement_client
      key = secret_key
      raise NotConfigured unless key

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
  @account_mutex = Mutex.new
  @account_checks = {}
end
