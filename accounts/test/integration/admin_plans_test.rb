require "test_helper"
require_relative "../support/admin_browser"

class AdminPlansTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  setup do
    @admin = account("operator@example.test", role: "admin")
    @target = account("subscriber@example.test")
    sign_in(@admin)
    @path = "/admin/users/#{@target.id}/change_plan"
    StripeCustomer.create!(user: @target, customer_id: "cus_test_1", livemode: false)
  end

  def remote(plan: "plus", ending: false)
    object = subscription_object(plan: plan, cancel_at_period_end: ending, period_end: 20.days.from_now.beginning_of_day)
    object[:items][:data][0][:price].merge!(currency: "usd", unit_amount: plan == "pro" ? 4900 : 2000,
      recurring: { interval: "month", interval_count: 1 })
    object
  end

  def subscribe
    @remote = remote
    stub_stripe(:get, "/subscriptions/sub_test_1") { @remote }
    stub_stripe(:post, "/invoices/create_preview") do |request|
      date = stripe_form(request).dig("subscription_details", "proration_date").to_i
      preview_object.merge(lines: { has_more: false, data: [{ amount: 1234, currency: "usd", period: { start: date },
        parent: { subscription_item_details: { subscription_item: "si_test_1", proration: true } } }] })
    end
    Billing::Sync.apply!(Stripe::Subscription.construct_from(@remote))
    Subscription.for(@target)
  end

  def price
    stub_stripe(:get, "/prices/price_test_pro", remote(plan: "pro").dig(:items, :data).first.fetch(:price))
  end

  def confirmation(plan)
    admin_post @path, plan: plan
    assert_response :success
    if plan == "pro" && !Subscription.for(@target).ending?
      assert_select "body", /Pro.*\$49 per month/m
      assert_select "body", /adjustment: \$12.34/m
    end
    css_select("input[name=confirmation]").sole["value"]
  end

  test "confirmed plan uses the fetched price and records the attempt before Stripe changes the plan" do
    row = subscribe
    read = price
    auth = confirmation("pro")
    assert_requested read, times: 1
    admin_patch @path, plan: "none", confirmation: auth
    assert_response :unprocessable_entity
    assert_empty AdminChange.where(field: "plan")
    update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      assert AdminChange.exists?(actor_id: @admin.id, target_id: @target.id, field: "plan")
      assert_equal "price_test_pro", stripe_form(request).dig("items", "0", "price")
      @remote = remote(plan: "pro")
    end
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :redirect
    assert_requested update, times: 1
    assert_equal "pro", row.reload.plan
  end

  test "ending at period end and complimentary upgrades keep the original end without renewing" do
    get "/admin/users/#{@target.id}"
    assert_select "select[disabled] option", "No subscription"
    row = subscribe
    auth = confirmation("none")
    cancel = stub_request(:post, "#{StripeStub::API}/subscriptions/sub_test_1")
      .with { |request| stripe_form(request).values_at("cancel_at_period_end") == ["true"] && !stripe_form(request).key?("items") }
      .to_return { stripe_json(@remote = remote(ending: true)) }
    admin_patch @path, plan: "none", confirmation: auth
    assert_response :redirect
    assert_requested cancel, times: 1
    assert_requested :post, %r{/subscriptions/}, times: 1
    assert row.reload.cancel_at_period_end?
    get "/admin/users/#{@target.id}"
    assert_select "select option", text: "Complimentary upgrade to Pro"
    assert_select "select option", text: /Starter/, count: 0
    price
    approval = confirmation("pro")
    end_date = row.current_period_end
    assert_select "p", /no additional charge and renewal stays off/
    stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
      form = stripe_form(request)
      assert_equal "none", form.fetch("proration_behavior")
      refute form.key?("cancel_at_period_end")
      @remote = remote(plan: "pro", ending: true)
    end
    admin_patch @path, plan: "pro", confirmation: approval
    assert_response :redirect
    assert_equal ["pro", true, end_date], row.reload.values_at(:plan, :cancel_at_period_end, :current_period_end)
    assert_equal @admin.id, BillingActivity.where(kind: "plan_changed").sole.actor_id
  end

  test "the plan control compares catalog and Stripe amounts in the same units" do
    row = subscribe
    row.update!(cancel_at_period_end: true, currency: "ugx", amount_cents: 500_000)
    Plan.find_by!(key: "starter").update!(currency: "ugx", amount_cents: 4999)
    Plan.find_by!(key: "pro").update!(currency: "ugx", amount_cents: 6000)

    get admin_user_path(@target)
    assert_response :success
    assert_select "select option", "Complimentary upgrade to Pro"
    assert_select "select option", text: /Complimentary upgrade to Starter/, count: 0
  end

  test "the admin change quote shows the Stripe price and proration in their own currency" do
    subscribe
    @remote.dig(:items, :data).first[:price].merge!(currency: "ugx", unit_amount: 500_000)
    target = remote(plan: "pro").dig(:items, :data).first.fetch(:price)
    stub_stripe(:get, "/prices/price_test_pro", target.merge(currency: "ugx", unit_amount: 600_000))
    stub_stripe(:post, "/invoices/create_preview") do |request|
      date = stripe_form(request).dig("subscription_details", "proration_date").to_i
      preview_object(currency: "ugx").merge(lines: { has_more: false, data: [{ amount: 12_345, currency: "ugx",
        period: { start: date }, parent: { subscription_item_details: { subscription_item: "si_test_1", proration: true } } }] })
    end

    admin_post @path, plan: "pro"
    assert_response :success
    assert_select "strong", "6000 UGX per month"
    assert_select "p", /Estimated next-invoice adjustment: 123\.45 UGX\./
    assert_equal [600_000, 12_345], SubscriptionReview.sole.terms.values_at("amount_cents", "adjustment_cents")
  end

  test "return to a grandfathered paid price shows its Stripe amount and billing interval" do
    subscribe
    recurring = { interval: "year", interval_count: 2, usage_type: "licensed" }
    funded = @remote.dig(:items, :data).first[:price].merge(currency: "ugx", unit_amount: 500_000, recurring: recurring)
    stub_stripe(:get, "/prices/price_test_plus", funded)
    @remote = remote(plan: "pro")
    item = @remote.dig(:items, :data).first
    item[:price].merge!(currency: "ugx", unit_amount: 900_000, recurring: recurring)
    @remote[:metadata] = { leverage_funded_price: "price_test_plus", leverage_grant_until: item.fetch(:current_period_end).to_s }

    confirmation("return-to-paid")
    assert_select "p", /5000 UGX per 2 years/
    assert_select "p", /There is no charge or credit/
  end

  test "an admin can return a complimentary upgrade to its retired paid price without changing renewal" do
    row = subscribe
    other = account("other-target@example.test")
    Plan.find_by!(key: "plus").update!(offered: false, stripe_price_id: "price_new_plus")
    stub_stripe(:get, "/invoices", { object: "list", data: [], has_more: false })
    @saved_environment["BILLING_PURCHASE_ACCOUNTS"] = ENV["BILLING_PURCHASE_ACCOUNTS"]
    ENV["BILLING_PURCHASE_ACCOUNTS"] = "none"
    [true, false].each do |ending|
      funded = remote.dig(:items, :data).first[:price].merge(unit_amount: 1700, active: !ending,
        billing_scheme: "per_unit", product: "prod_plus", tax_behavior: "exclusive",
        recurring: { interval: "month", interval_count: 1, usage_type: "licensed" })
      stub_stripe(:get, "/prices/price_test_plus", funded)
      @remote = remote(plan: "pro", ending: ending)
      term_end = @remote.dig(:items, :data).first.fetch(:current_period_end)
      @remote[:metadata] = { leverage_funded_price: "price_test_plus", leverage_grant_until: term_end.to_s }
      get plans_admin_user_path(@target)
      assert_response :success
      assert_select "dd", /Plus/
      assert_select "option[value='return-to-paid']", text: "Return to paid plan"
      assert_select "option[value=starter]", count: 0
      auth = confirmation("return-to-paid")
      assert_select "p", /Plus.*\$17.*month/m
      assert_select "p", ending ? /renewal stays off/ : /renewal stays on/
      assert_select "p", text: /Stripe archived the original price/, count: ending ? 1 : 0
      csrf = admin_token
      @admin.update!(role: "user")
      patch @path, params: { plan: "return-to-paid", confirmation: auth, authenticity_token: csrf }
      assert_response :forbidden
      @admin.update!(role: "admin")
      admin_patch @path, plan: "starter", confirmation: auth
      assert_response :unprocessable_entity
      admin_patch change_plan_admin_user_path(other), plan: "return-to-paid", confirmation: auth
      assert_response :unprocessable_entity
      assert_requested :post, "https://api.stripe.com/v1/subscriptions/sub_test_1", times: ending ? 0 : 1
      update = stub_stripe(:post, "/subscriptions/sub_test_1") do |request|
        params = stripe_form(request)
        item = params.fetch("items").fetch("0")
        if ending
          assert_nil item["price"]
          assert_equal({ "product" => "prod_plus", "currency" => "usd", "unit_amount" => "1700",
            "tax_behavior" => "exclusive", "recurring" => { "interval" => "month", "interval_count" => "1" } }, item["price_data"])
        else
          assert_equal "price_test_plus", item["price"]
        end
        assert_equal "none", params["proration_behavior"]
        refute params.key?("cancel_at")
        refute params.key?("cancel_at_period_end")
        @remote = remote(ending: ending)
        @remote.dig(:items, :data).first[:price] = ending ? funded.merge(id: "price_inline_plus") : funded
        @remote[:metadata] = params.fetch("metadata")
        @remote
      end
      admin_patch @path, plan: "return-to-paid", confirmation: auth
      assert_response :redirect
      assert_requested update, times: ending ? 1 : 2
      assert_equal ["plus", nil, ending, Time.at(term_end)], row.reload.values_at(:plan, :grant_funded_plan, :cancel_at_period_end, :current_period_end)
      if ending
        restored = RestoredSubscriptionPrice.find_by!(user: @target, price_id: "price_inline_plus")
        assert_equal "price_test_plus", restored.original_price_id
      end
    end
  end

  test "an unsafe portal blocks a classic complimentary upgrade at review and confirmation with an operator remedy" do
    row = subscribe
    @remote = remote(ending: true)
    Billing::Sync.apply!(Stripe::Subscription.construct_from(@remote))
    price
    @saved_environment["STRIPE_PORTAL_CONFIGURATION"] = ENV["STRIPE_PORTAL_CONFIGURATION"]
    ENV["STRIPE_PORTAL_CONFIGURATION"] = "bpc_review"
    unsafe = { id: "bpc_review", object: "billing_portal.configuration", active: true,
      features: { subscription_update: { enabled: true, default_allowed_updates: ["price"], proration_behavior: "create_prorations" },
        subscription_cancel: { enabled: true, mode: "at_period_end" } } }
    portal = "/billing_portal/configurations/bpc_review"
    stub_stripe(:get, portal, unsafe)
    admin_post @path, plan: "pro"
    assert_response :conflict
    assert_select "[role=status]", /portal/i
    assert_select "a[href=?]", plans_admin_user_path(@target), text: "Return to plans"
    assert_empty SubscriptionReview.where(user: @target)
    stub_stripe(:get, portal, unsafe.merge(features: unsafe[:features].merge(subscription_update: { enabled: false })))
    auth = confirmation("pro")
    assert_select "p", /Keep portal prorations off/
    stub_stripe(:get, portal, unsafe)
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :conflict
    assert_select "[role=status]", /portal/i
    assert_select "a[href=?]", plans_admin_user_path(@target), text: "Return to plans"
    assert_not_requested :post, "#{StripeStub::API}/subscriptions/sub_test_1"
    assert_equal "plus", row.reload.plan
  end

  test "an ongoing subscription at an unknown price has a disabled Unknown plan control" do
    row = subscribe
    row.update!(plan: nil)
    [admin_users_path, admin_user_path(@target)].each do |path|
      get path
      assert_response :success
      assert_select "select#plan-#{@target.id}[disabled] option", text: "Unknown plan", count: 1
    end
    assert row.still_billed?
    get @path, params: { plan: "pro" }
    assert_response :conflict
    assert_not_requested :get, %r{/prices/}
  end

  test "the plan review route is read only and the signed confirmation belongs in the submitted form" do
    assert_recognizes({ controller: "admin/users", action: "review_plan", id: @target.id },
      { path: @path, method: :get })
    subscribe
    approval = confirmation("none")
    review = SubscriptionReview.sole
    get change_plan_admin_user_path(@target, plan: "none")
    assert_response :success
    assert_select "form[method=post] button", text: "Review cancellation"
    assert_select "input[name=confirmation]", count: 0
    head change_plan_admin_user_path(@target, plan: "none")
    assert_response :success
    assert_equal review.id, SubscriptionReview.sole.id
    post @path, params: { plan: "none" }
    assert_response :unprocessable_entity
    assert_equal review.id, SubscriptionReview.sole.id
    admin_patch change_plan_admin_user_path(@target, confirmation: approval), plan: "none"
    assert_response :unprocessable_entity
    assert_empty AdminChange.where(field: "plan")
    refute Subscription.for(@target).ending?
    stub_stripe(:post, "/subscriptions/sub_test_1") { @remote = remote(ending: true) }
    admin_patch @path, plan: "none", confirmation: approval
    assert_response :redirect
    assert Subscription.for(@target).ending?
  end

  # An independent connection must see the committed audit and be able to
  # acquire the same admin locks while Stripe is answering either operation.
  uses_transaction :test_stripe_calls_release_admin_locks
  def test_stripe_calls_release_admin_locks
    subscribe
    price
    %w[pro none].each_with_index do |plan, index|
      approval = confirmation(plan)
      stub_stripe(:post, "/subscriptions/sub_test_1") do
        Thread.new do
          User.connection_pool.with_connection do |db|
            User.transaction do
              db.execute("SET LOCAL lock_timeout = '1s'")
              User.with_admin_access_lock do
                assert_equal @admin.id, User.lock("FOR UPDATE NOWAIT").find(@admin.id).id
                assert_equal index + 1, AdminChange.where(actor_id: @admin.id, target_id: @target.id, field: "plan").count
              end
            end
          end
        end.value
        @remote = remote(plan: "pro", ending: plan == "none")
      end
      admin_patch @path, plan: plan, confirmation: approval
      assert_response :redirect
    end
  ensure
    AdminChange.where(actor_id: @admin.id).delete_all
    User.where(id: [@admin.id, @target.id]).destroy_all
  end

  # Stripe applies the update, and its answer is lost on the way back.
  # Returns the idempotency keys of the requests that reached Stripe.
  def lose_update_answer
    keys = []
    stub_request(:post, "#{StripeStub::API}/subscriptions/sub_test_1").to_return do |request|
      keys << request.headers["Idempotency-Key"]
      @remote = remote(plan: "pro")
      raise Net::ReadTimeout
    end
    keys
  end

  # Stripe's signed event for that update, carrying the request's key.
  def deliver_plan_change(key)
    payload = JSON.parse(event_payload("customer.subscription.updated", @remote))
    payload["request"] = { id: "req_lost", idempotency_key: key }
    payload.fetch("data")["previous_attributes"] = { items: { data: [{ id: "si_test_1", price: { id: StripeStub::PRICES["plus"] } }] } }
    deliver JSON.generate(payload)
    assert_response :ok
  end

  def assert_admin_plan_change
    change = BillingActivity.where(kind: "plan_changed").sole
    assert_equal ["admin", @admin.id, "plus", "pro"], change.values_at(:actor, :actor_id, :previous_plan, :plan)
  end

  test "a confirmation sent again after Stripe lost its answer leaves the change to the admin when the event comes later" do
    row = subscribe
    price
    auth = confirmation("pro")
    keys = lose_update_answer
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :service_unavailable
    sent = keys.size
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :conflict
    assert_equal sent, keys.size, "the second confirmation wrote nothing to Stripe"
    assert_equal "pro", row.reload.plan
    deliver_plan_change(keys.uniq.sole)
    assert_admin_plan_change
  end

  test "a confirmation sent again after Stripe lost its answer leaves the change to the admin when the event comes first" do
    row = subscribe
    price
    auth = confirmation("pro")
    keys = lose_update_answer
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :service_unavailable
    deliver_plan_change(keys.uniq.sole)
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :conflict
    assert_equal "pro", row.reload.plan
    assert_admin_plan_change
  end

  test "a review of another plan after Stripe lost its answer leaves the change to the admin" do
    subscribe
    price
    auth = confirmation("pro")
    keys = lose_update_answer
    admin_patch @path, plan: "pro", confirmation: auth
    assert_response :service_unavailable
    confirmation("starter")
    deliver_plan_change(keys.uniq.sole)
    assert_admin_plan_change
    recent = SubscriptionReview.where(user: @target).pluck(:id)
    assert_equal 2, recent.size
    SubscriptionReview.create!(user: @target, livemode: false, actor: "admin:#{@admin.id}", terms: {},
      consumed_at: Time.current, created_at: (StripeEvent::RETENTION + 1.minute).ago)
    SubscriptionReview.prune
    assert_equal recent.sort, SubscriptionReview.where(user: @target).pluck(:id).sort, "prune keeps recent reviews only"
    travel(StripeEvent::RETENTION + 1.minute) { SubscriptionReview.prune }
    assert_empty SubscriptionReview.where(user: @target)
  end

  test "a review replaced by a newer one can no longer be confirmed" do
    subscribe
    price
    replaced = confirmation("pro")
    confirmation("starter")
    admin_patch @path, plan: "pro", confirmation: replaced
    assert_response :conflict
    assert_not_requested :post, "#{StripeStub::API}/subscriptions/sub_test_1"
  end

  test "billing failures preserve the plan and the audit of each confirmed attempt" do
    row = subscribe
    price
    auth = confirmation("pro")
    stub_stripe(:post, "/subscriptions/sub_test_1", { error: { type: "invalid_request_error", message: "unavailable" } }, status: 400)
    [true, false].each_with_index do |configured, i|
      ENV.delete("STRIPE_SECRET_KEY") unless configured
      admin_patch @path, plan: "pro", confirmation: auth
      assert_response :service_unavailable
      assert_select "[role=status]", "Stripe could not confirm the result. Check the subscription and review again."
      assert_equal "plus", row.reload.plan
      assert_equal i + 1, AdminChange.where(actor_id: @admin.id, field: "plan").count
    end
    get "/admin/users/#{@target.id}"
    assert_select "select[name=plan][disabled]"
    assert_not_includes response.body, "$49 per month"
  end
end
