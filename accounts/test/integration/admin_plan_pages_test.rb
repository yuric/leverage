require "test_helper"
require_relative "../support/admin_browser"

# The admin's Plans pages (owner, 2026-12-02): the plans the Mac reads from
# GET /subscription/plans, with Stripe stubbed at the HTTP layer.
class AdminPlanPagesTest < ActionDispatch::IntegrationTest
  include StripeStub
  include AdminBrowser

  FORM = { name: "Team", stripe_price_id: "price_test_team", includes: "Everything in Leverage\r\n\r\n  Shared seats  \n",
           support: "Email support", position: "4", offered: "1" }.freeze

  setup do
    @admin = account("operator@example.test", role: "admin")
    sign_in(@admin)
  end

  def stripe_price(id, amount: 4900, currency: "usd", active: true, type: "recurring", interval: "month", count: 1, usage: "licensed")
    recurring = type == "recurring" ? { interval: interval, interval_count: count, usage_type: usage } : nil
    stub_stripe(:get, "/prices/#{id}", { id: id, object: "price", active: active, type: type, unit_amount: amount,
      currency: currency, recurring: recurring })
  end

  def plan_changes
    AdminChange.where(actor_id: @admin.id).order(:id).pluck(:target_id, :field)
  end

  def subscriber(email, plan, livemode: false, status: "active")
    user = account(email)
    Subscription.create!(user: user, livemode: livemode, stripe_subscription_id: "sub_#{SecureRandom.hex(4)}",
      stripe_created_at: Time.current, plan: plan, status: status, current_period_end: 1.month.from_now)
  end

  test "the list and the edit page show each plan's feature lines above its own lines, read-only" do
    Plan.find_by!(key: "plus").update!(includes: ["Everything in Leverage", "Early access"])
    get "/admin/plans"
    assert_select "th", "Includes"
    plus = css_select("tbody tr").find { |row| row.at_css("td code")&.text == "plus" }
    assert_equal ["Up to 8 agents", "Up to 5 API tokens", "1 hosted app", "Chat and delegation", "Analytics", "Imaginarium",
      "Everything in Leverage", "Early access"], plus.css("li").map(&:text)
    get "/admin/plans/pro/edit"
    assert_equal ["Unlimited agents", "Unlimited API tokens", "10 hosted apps", "Chat and delegation", "Analytics", "Imaginarium"],
      css_select(".plan-features-lines li").map(&:text)
    assert_select ".plan-features-lines input, .plan-features-lines textarea", 0
    assert_select ".plan-features-lines a[href='/admin/settings']", "Settings"
  end

  test "the list shows each plan in display order with its price, status and ongoing subscribers in this Stripe mode" do
    Plan.find_by!(key: "starter").update!(offered: false)
    subscriber("a@example.test", "plus")
    subscriber("b@example.test", "plus", status: "past_due")
    subscriber("c@example.test", "plus", status: "canceled")
    subscriber("d@example.test", "plus", livemode: true)
    subscriber("e@example.test", "starter")
    get "/admin/plans"
    assert_response :success
    assert_select "nav a[href='/admin/plans'][aria-current=page]", "Plans"
    rows = css_select("tbody tr").map { |row| row.css("td").map { |cell| cell.text.strip }.tap { |cells| cells.delete_at(3) } }
    assert_equal [
      ["Pro", "pro", "$100 a month", "Offered", "0", "Edit"],
      ["Starter", "starter", "$7 a month", "Retired", "1", "Edit"],
      ["Plus", "plus", "$20 a month", "Offered", "2", "Edit"]
    ], rows
    assert_select "a[href='/admin/plans/plus/edit']", "Edit"
    assert_select "a[href='/admin/plans/new']", "New plan"
    assert_select "[style], script:not([src])", count: 0
  end

  test "a new plan takes its amount and currency from its Stripe Price and records each field with no account" do
    read = stripe_price("price_test_team", amount: 4900, currency: "eur")
    get "/admin/plans/new"
    assert_response :success
    assert_select "input[name='plan[amount_cents]']", count: 0
    admin_post "/admin/plans", plan: FORM.merge(key: "team", amount_cents: "1", currency: "usd")
    assert_redirected_to "/admin/plans"
    assert_requested read, times: 1
    plan = Plan.find_by!(key: "team")
    assert_equal ["Team", 4900, "eur", "month", ["Everything in Leverage", "Shared seats"], "Email support", 4, true, "price_test_team", []],
      [plan.name, plan.amount_cents, plan.currency, plan.interval, plan.includes, plan.support, plan.position, plan.offered,
        plan.stripe_price_id, plan.former_stripe_price_ids]
    assert_equal %w[plan_key plan_name plan_amount_cents plan_currency plan_interval plan_includes plan_support plan_position
      plan_offered plan_stripe_price_id].sort, plan_changes.map(&:last).sort
    assert plan_changes.all? { |target, _| target.nil? }
    assert_equal PlanFeature.where(plan_key: nil).pluck(:feature, :enabled, :max_count).sort,
      PlanFeature.where(plan_key: "team").pluck(:feature, :enabled, :max_count).sort, "a new plan starts with No subscription's features"
    follow_redirect!
    assert_select "[role=status]", "Added the Team plan."
    assert_select "td", "€49 a month"
  end

  test "a Price that is not an active, licensed, monthly recurring Price is refused and nothing is saved" do
    stub_stripe(:get, "/prices/price_missing", { error: { type: "invalid_request_error", message: "No such price" } }, status: 404)
    stripe_price("price_inactive", active: false)
    stripe_price("price_once", type: "one_time")
    stripe_price("price_yearly", interval: "year")
    stripe_price("price_quarterly", count: 3)
    stripe_price("price_metered", usage: "metered")
    stripe_price("price_free", amount: nil)
    {
      "price_missing" => "Stripe has no Price with this id.",
      "price_inactive" => "This Stripe Price is not active.",
      "price_once" => "Use a recurring Price billed every month.",
      "price_yearly" => "Use a recurring Price billed every month.",
      "price_quarterly" => "Use a recurring Price billed every month.",
      "price_metered" => "Use a licensed Price, not a metered one.",
      "price_free" => "Use a Price with a fixed amount."
    }.each do |price, message|
      admin_post "/admin/plans", plan: FORM.merge(key: "team", stripe_price_id: price)
      assert_response :unprocessable_entity
      assert_select "#error-stripe_price_id", message
      assert_select "input[name='plan[stripe_price_id]'][aria-invalid=true][value=?]", price
      admin_patch "/admin/plans/plus", plan: { stripe_price_id: price }
      assert_response :unprocessable_entity
    end
    assert_nil Plan.find_by(key: "team")
    assert_equal ["price_test_plus", []], Plan.find_by!(key: "plus").then { |plan| [plan.stripe_price_id, plan.former_stripe_price_ids] }
    assert_empty plan_changes
  end

  test "moving a plan to a new Price keeps the former one, takes its amount and leaves other fields alone" do
    read = stripe_price("price_test_plus_2", amount: 2500)
    get "/admin/plans/plus/edit"
    assert_response :success
    assert_select "input[name='plan[key]']", count: 0
    assert_select "input[name='plan[stripe_price_id]'][value=price_test_plus]"
    assert_select "textarea[name='plan[includes]']", "Everything in Leverage"
    admin_patch "/admin/plans/plus", plan: { stripe_price_id: " price_test_plus_2 ", key: "other", amount_cents: "1" }
    assert_redirected_to "/admin/plans"
    assert_requested read, times: 1
    plan = Plan.find_by!(key: "plus")
    assert_equal ["Plus", 2500, "price_test_plus_2", ["price_test_plus"]],
      [plan.name, plan.amount_cents, plan.stripe_price_id, plan.former_stripe_price_ids]
    assert_equal %w[plan_amount_cents plan_stripe_price_id], plan_changes.map(&:last).sort
    assert_equal "plus", Billing.plan_for_price("price_test_plus")

    # The same Price again is not read from Stripe a second time.
    admin_patch "/admin/plans/plus", plan: FORM.except(:position).merge(name: "Plus+", stripe_price_id: "price_test_plus_2")
    assert_redirected_to "/admin/plans"
    assert_requested read, times: 1
    assert_equal "Plus+", plan.reload.name
    assert_includes plan_changes.map(&:last), "plan_name"
    admin_patch "/admin/plans/plus", plan: { stripe_price_id: "price_test_pro" }
    assert_response :unprocessable_entity
    assert_select "#error-stripe_price_id", "Stripe Price belongs to another plan"
  end

  test "retiring is refused for the last offered plan, and an offered plan needs a Price while billing is on" do
    admin_patch "/admin/plans/starter", plan: { offered: "0" }
    assert_redirected_to "/admin/plans"
    admin_patch "/admin/plans/plus", plan: { offered: "0" }
    assert_redirected_to "/admin/plans"
    admin_patch "/admin/plans/pro", plan: { offered: "0" }
    assert_response :unprocessable_entity
    assert_select "#error-offered", /last offered plan/
    assert Plan.find_by!(key: "pro").offered
    assert_equal %w[plan_offered plan_offered], plan_changes.map(&:last)
    assert Billing.configured?

    admin_patch "/admin/plans/starter", plan: { offered: "1", stripe_price_id: "" }
    assert_response :unprocessable_entity
    assert_select "#error-stripe_price_id", "Enter the Stripe Price that billing uses for this plan."
    refute Plan.find_by!(key: "starter").offered
  end

  test "with billing off no Price can be set and the amount and currency are entered" do
    ENV.delete("STRIPE_SECRET_KEY")
    get "/admin/plans/new"
    assert_response :success
    assert_select "input[name='plan[stripe_price_id]'][disabled]"
    assert_select ".field-help", /Billing is off/
    admin_post "/admin/plans", plan: FORM.merge(key: "team", amount_cents: "1250", currency: "CHF")
    assert_redirected_to "/admin/plans"
    plan = Plan.find_by!(key: "team")
    assert_equal [1250, "chf", nil], [plan.amount_cents, plan.currency, plan.stripe_price_id]
    admin_patch "/admin/plans/team", plan: { amount_cents: "0" }
    assert_response :unprocessable_entity
    assert_select "#error-amount_cents", /Amount/
    admin_post "/admin/plans", plan: FORM.merge(key: "Bad Key", amount_cents: "100", currency: "usd")
    assert_response :unprocessable_entity
    assert_select "#error-key"
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "Stripe failing leaves the plan unchanged" do
    stub_stripe(:get, "/prices/price_test_plus_2", { error: { type: "api_error", message: "unavailable" } }, status: 500)
    admin_patch "/admin/plans/plus", plan: { stripe_price_id: "price_test_plus_2" }
    assert_response :service_unavailable
    assert_select "[role=status]", "Stripe didn’t answer, so the plan is unchanged. Try again."
    assert_equal "price_test_plus", Plan.find_by!(key: "plus").stripe_price_id
    assert_empty plan_changes
  end

  test "an unknown plan is not found, and malformed or unauthenticated writes are refused" do
    get "/admin/plans/enterprise/edit"
    assert_response :not_found
    patch "/admin/plans/plus", params: { plan: { name: "Forged" } }
    assert_response :unprocessable_entity
    admin_patch "/admin/plans/plus", plan: { name: ["Forged"] }
    assert_response :bad_request
    assert_equal "Plus", Plan.find_by!(key: "plus").name
    assert_empty plan_changes
  end

  test "only a signed-in admin's browser session reaches the pages" do
    user = account("member@example.test")
    token = UserSession.issue(user, "native")
    get "/admin/plans", headers: { "Authorization" => "Bearer #{token}" }
    assert_response :not_acceptable
    get "/admin/plans", headers: { "Accept" => "application/json" }
    assert_response :not_acceptable
    reset!
    host! "accounts.example.test"
    get "/admin/plans"
    assert_redirected_to "/session/new"
    sign_in(user)
    %w[/admin/plans /admin/plans/new /admin/plans/plus/edit].each do |path|
      get path
      assert_response :forbidden
    end
    post "/admin/plans", params: { plan: FORM.merge(key: "team") }
    assert_response :forbidden
    assert_nil Plan.find_by(key: "team")
  end
end
