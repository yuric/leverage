require "webmock/minitest"

# Stands in for Stripe at the HTTP layer: no test reaches a Stripe endpoint.
# The keys are made up per run, so a test can look for them in logs and rows.
module StripeStub
  API = "https://api.stripe.com/v1".freeze
  PRICES = { "starter" => "price_test_starter", "plus" => "price_test_plus", "pro" => "price_test_pro" }.freeze
  # The three plans the migration creates, with the made-up Prices.
  PLANS = [
    { key: "pro", name: "Pro", amount_cents: 10_000, position: 1,
      support: "Private email support, answered within one business day" },
    { key: "starter", name: "Starter", amount_cents: 700, position: 2, support: "Community support through GitHub" },
    { key: "plus", name: "Plus", amount_cents: 2000, position: 3,
      support: "Private email support, answered within three business days" }
  ].freeze

  def self.secret_key = @secret_key ||= "sk_" + "test_" + SecureRandom.alphanumeric(32)
  def self.webhook_secret = @webhook_secret ||= "whsec_" + SecureRandom.alphanumeric(32)

  def self.environment
    { "STRIPE_SECRET_KEY" => secret_key, "STRIPE_WEBHOOK_SECRET" => webhook_secret }
  end

  # Puts the three plans and their features back as the migration made
  # them, each plan on its made-up Price. A test that does not run in a transaction leaves them.
  def self.seed_plans
    rows = PLANS.map do |plan|
      plan.merge(currency: "usd", interval: "month", includes: ["Everything in Leverage"], offered: true,
        stripe_price_id: PRICES.fetch(plan[:key]), former_stripe_price_ids: [])
    end
    Plan.upsert_all(rows, unique_by: :key)
    seed_features
  end

  # The migration's feature rows for No subscription and the three plans.
  def self.seed_features
    now = Time.current
    rows = PlanFeature::DEFAULTS.flat_map do |plan_key, features|
      features.map do |feature, (enabled, count)|
        { plan_key: plan_key, feature: feature, enabled: enabled, max_count: count, created_at: now, updated_at: now }
      end
    end
    PlanFeature.delete_all
    PlanFeature.insert_all(rows)
  end

  def self.included(base)
    base.setup do
      @saved_environment = StripeStub.environment.keys.index_with { |key| ENV[key] }
      ENV.update(StripeStub.environment)
      Billing.forget_account_checks
      StripeStub.seed_plans
      WebMock.disable_net_connect!
      stub_stripe(:get, "/billing_portal/configurations", { object: "list", has_more: false, data: [{
        id: "bpc_test", object: "billing_portal.configuration", active: true, features: {
          customer_update: { enabled: true, allowed_updates: %w[address tax_id] },
          subscription_update: { enabled: false }, subscription_cancel: { enabled: true, mode: "at_period_end" }
        } }] })
      # The state read asks Stripe for the next invoice. Unless a test says
      # otherwise, Stripe cannot preview it, and the read leaves it out.
      stub_stripe(:post, "/invoices/create_preview", { error: { type: "invalid_request_error", message: "No upcoming invoice" } }, status: 404)
      # Saving a plan reads its Price again; the seeded plans' Prices match them.
      PLANS.each do |plan|
        stub_stripe(:get, "/prices/#{PRICES.fetch(plan[:key])}", { id: PRICES.fetch(plan[:key]), object: "price", active: true,
          type: "recurring", unit_amount: plan[:amount_cents], currency: "usd",
          recurring: { interval: "month", interval_count: 1, usage_type: "licensed" } })
      end
    end
    base.teardown do
      @saved_environment.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      WebMock.reset!
    end
  end

  # Stands in for Stripe's Checkout Sessions with their idempotency layer,
  # as Stripe documents it: a key used before answers what it answered then
  # when the parameters are the same, and is refused when they differ. It
  # creates cs_test_1, cs_test_2 and so on, lists a Customer's sessions,
  # and reads and expires one.
  class Sessions
    REPLAY_REFUSED = { type: "idempotency_error",
      message: "Keys for idempotent requests can only be used with the same parameters they were first used with." }.freeze

    # Every create request that reached Stripe, as [key, form], and the
    # sessions it created, by id.
    attr_reader :sent, :created
    # A callable run on each create request before it reaches Stripe, and
    # one run after Stripe handled it and before its answer leaves: either
    # may raise, as a network that fails before or after the request.
    attr_accessor :before_arrival, :before_answer
    # Prices Stripe refuses, and what it answers a key it has answered
    # before instead of answering the same again: a refusal (true) or the
    # failure it kept for the key (500).
    attr_reader :archived
    attr_accessor :refuse_replays
    # Raised by the list of sessions while set, as a network that is down.
    attr_accessor :list_failure
    # A callable run after Stripe read a list and before its answer leaves.
    attr_accessor :after_list
    # While set, Stripe fails every create it has not answered before with
    # a 500, creates no session, and keeps that answer for the key. Keys
    # in `failed` are answered so whenever they arrive.
    attr_accessor :failing
    attr_reader :failed

    def initialize(test)
      @test = test
      @sent = []
      @created = {}
      @answers = {}
      @archived = []
      @failed = []
      @mutex = Mutex.new
      sessions = %r{\A#{Regexp.escape(API)}/checkout/sessions}
      test.stub_request(:post, /#{sessions.source}\z/).to_return { |request| json(*create(request)) }
      test.stub_request(:get, /#{sessions.source}\?/).to_return { |request| json(200, list(request)) }
      test.stub_request(:get, %r{#{sessions.source}/(cs_test_\d+)\z}).to_return { |request| json(200, @created.fetch(id_in(request))) }
      test.stub_request(:get, %r{#{sessions.source}/(cs_test_\d+)/line_items(\?.*)?\z}).to_return { |request| json(200, line_items(id_in(request))) }
      test.stub_request(:post, %r{#{sessions.source}/(cs_test_\d+)/expire\z}).to_return { |request| json(*expire(id_in(request))) }
    end

    def complete(id, subscription:)
      @created.fetch(id).merge!(status: "complete", subscription: subscription)
    end

    def prices
      @created.values.map { |session| session.fetch(:price) }
    end

    private

    def create(request)
      before_arrival&.call
      answer = @mutex.synchronize { handle(request.headers["Idempotency-Key"], Rack::Utils.parse_nested_query(request.body)) }
      before_answer&.call
      answer
    end

    def handle(key, form)
      @sent << [key, form]
      saved = @answers[key]
      failed << key if failing && !saved
      return [500, { error: { type: "api_error", message: "made-up failure kept for the key" } }] if failed.include?(key)
      return [400, { error: REPLAY_REFUSED }] if saved && saved.first != form
      return [500, { error: { type: "api_error", message: "made-up failure kept for the key" } }] if saved && refuse_replays == 500
      return [400, { error: { type: "invalid_request_error", message: "made-up refusal of a key already answered" } }] if saved && refuse_replays
      return saved.last if saved

      price = form.dig("line_items", "0", "price")
      # A request Stripe refuses before it runs is not remembered.
      return [400, { error: { type: "invalid_request_error", message: "The price specified is inactive." } }] if archived.include?(price)

      id = "cs_test_#{@created.size + 1}"
      @created[id] = @test.checkout_object(id).merge(customer: form.fetch("customer"), metadata: form.fetch("metadata"), price: price)
      @answers[key] = [form, [200, @created[id].dup]]
      @answers[key].last
    end

    def list(request)
      raise list_failure if list_failure

      query = Rack::Utils.parse_nested_query(request.uri.query)
      data = @created.values.select { |session| session[:customer] == query["customer"] && session[:created] >= query.dig("created", "gte").to_i }
      answer = { object: "list", data: data.map(&:dup), has_more: false, url: "/v1/checkout/sessions" }
      after_list&.call
      answer
    end

    def line_items(id)
      { object: "list", has_more: false, url: "/v1/checkout/sessions/#{id}/line_items",
        data: [{ id: "li_test_1", object: "item", quantity: 1, price: { id: @created.fetch(id).fetch(:price), object: "price" } }] }
    end

    def expire(id)
      session = @created.fetch(id)
      return [400, { error: { type: "invalid_request_error", message: "Only open sessions can be expired." } }] unless session[:status] == "open"

      [200, session.merge!(status: "expired")]
    end

    def id_in(request)
      request.uri.path[/cs_test_\d+/]
    end

    def json(status, body)
      @test.stripe_json(body, status: status)
    end
  end

  def stripe_sessions
    @stripe_sessions ||= Sessions.new(self)
  end

  def stripe_json(body, status: 200)
    { status: status, body: JSON.generate(body), headers: { "Content-Type" => "application/json", "Request-Id" => "req_test" } }
  end

  def stub_stripe(method, path, body = nil, status: 200)
    stub = stub_request(method, %r{\A#{Regexp.escape(API)}#{path}(\?.*)?\z})
    block_given? ? stub.to_return { |request| stripe_json(yield(request), status: status) } : stub.to_return(stripe_json(body, status: status))
  end

  # The Customer's subscriptions, as the state read lists them when a
  # webhook may have been missed (Billing::Reread).
  def stub_subscription_list(*subscriptions)
    stub_stripe(:get, "/subscriptions", { object: "list", has_more: false, url: "/v1/subscriptions", data: subscriptions })
  end

  def stripe_form(request)
    Rack::Utils.parse_nested_query(request.body)
  end

  def customer_object(id = "cus_test_1")
    { id: id, object: "customer", invoice_settings: { default_payment_method: nil } }
  end

  def checkout_object(id, status: "open", subscription: nil, plan: "plus")
    { id: id, object: "checkout.session", status: status, url: "https://checkout.stripe.com/c/pay/#{id}",
      created: Time.current.to_i, expires_at: 1.day.from_now.to_i, customer: "cus_test_1", subscription: subscription,
      metadata: { plan: plan } }
  end

  def card_method(wallet: nil)
    { id: "pm_test_1", object: "payment_method", type: "card",
      card: { brand: "visa", last4: "4242", exp_month: 12, exp_year: 2030, wallet: wallet && { type: wallet } } }
  end

  def subscription_object(id = "sub_test_1", plan: "plus", status: "active", period_end: Time.utc(2027, 1, 15),
                          cancel_at_period_end: false, cancel_at: nil, created: Time.utc(2026, 12, 15), customer: "cus_test_1",
                          payment_method: card_method)
    { id: id, object: "subscription", status: status, created: created.to_i, customer: customer_object(customer),
      cancel_at_period_end: cancel_at_period_end, cancel_at: cancel_at&.to_i, ended_at: status == "canceled" ? Time.current.to_i : nil,
      default_payment_method: payment_method,
      items: { object: "list", data: [{ id: "si_test_1", object: "subscription_item", current_period_end: period_end.to_i,
        price: { id: PRICES.fetch(plan, plan), object: "price" } }] } }
  end

  def invoice_object(id = "in_test_1", status: "open", amount_due: 2000, subscription: "sub_test_1", attempt_count: 1)
    { id: id, object: "invoice", status: status, amount_due: amount_due, currency: "usd", customer: "cus_test_1",
      attempt_count: attempt_count,
      parent: { type: "subscription_details", subscription_details: { subscription: subscription } } }
  end

  # A preview of the subscription's next invoice, tax included.
  def preview_object(amount_due: 2163, currency: "usd")
    { id: "upcoming_in_test_1", object: "invoice", status: "draft", amount_due: amount_due, currency: currency,
      customer: "cus_test_1", total: amount_due }
  end

  # A paid invoice of a plan, with its line's price; a proration line first
  # when one is given, as Stripe sorts them.
  def paid_invoice(id, plan: "plus", paid_at: Time.utc(2026, 12, 15), amount_paid: 2000, proration_price: nil, hosted: true)
    line = ->(price, proration) do
      { id: "il_#{SecureRandom.hex(4)}", object: "line_item", amount: amount_paid, currency: "usd",
        parent: { type: "subscription_item_details", subscription_item_details: { proration: proration, subscription: "sub_test_1" } },
        pricing: { type: "price_details", price_details: { price: price, product: "prod_test_1" } } }
    end
    lines = [line.call(plan ? StripeStub::PRICES.fetch(plan, plan) : "price_other", false)]
    lines.unshift(line.call(proration_price, true)) if proration_price
    { id: id, object: "invoice", status: "paid", amount_paid: amount_paid, currency: "usd", customer: "cus_test_1",
      created: paid_at.to_i - 60, status_transitions: { paid_at: paid_at.to_i },
      hosted_invoice_url: hosted ? "https://invoice.stripe.com/i/acct_test/#{id}" : nil,
      invoice_pdf: hosted ? "https://pay.stripe.com/invoice/acct_test/#{id}/pdf" : nil,
      lines: { object: "list", data: lines, has_more: false } }
  end

  def event_payload(type, object, id: "evt_#{SecureRandom.hex(8)}", created: Time.current, livemode: false)
    JSON.generate({ id: id, object: "event", type: type, livemode: livemode, created: created.to_i,
      api_version: Stripe::ApiVersion::CURRENT, data: { object: object } })
  end

  def signature_for(payload, secret: StripeStub.webhook_secret, at: Time.current)
    signature = Stripe::Webhook::Signature.compute_signature(at, payload, secret)
    Stripe::Webhook::Signature.generate_header(at, signature)
  end

  def deliver(payload, signature: signature_for(payload))
    post "/stripe/webhook", params: payload, headers: { "Content-Type" => "application/json", "Stripe-Signature" => signature }
  end
end
