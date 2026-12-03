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
    rows = css_select("tbody tr").map { |row| row.css("td").map { |cell| cell.text.strip }.tap { |cells| cells.delete_at(3); cells.pop } }
    assert_equal [
      ["Pro", "pro", "$100 a month", "Offered", "0"],
      ["Starter", "starter", "$7 a month", "Retired", "1"],
      ["Plus", "plus", "$20 a month", "Offered", "2"]
    ], rows
    assert_select "a[href='/admin/plans/plus/edit']", "Edit"
    assert_select "a[href='/admin/plans/new']", "New plan"
    assert_select "[style], script:not([src])", count: 0
  end

  test "move controls show the current neighbors including retired plans and disable boundaries" do
    Plan.find_by!(key: "starter").update!(offered: false)
    Plan.where(key: %w[starter plus]).update_all(name: "Shared")
    get "/admin/plans"
    assert_select "button[aria-label='Move up for Pro (pro)'][disabled]"
    assert_select "button[aria-label='Move down for Shared (plus)'][disabled]"
    assert_select "button[aria-label='Move down for Shared (starter)']:not([disabled])"
    assert_select "form[action='/admin/plans/starter/move'][method=post]", count: 2
    assert_select "form[action='/admin/plans/starter/move']" do |forms|
      assert_equal [["up", "pro"], ["down", "plus"]], forms.map { |form|
        %w[direction neighbor_key].map { |field| form.at_css("input[name='#{field}']")["value"] }
      }
    end
  end

  test "moving a retired plan swaps distinct positions, audits both rows and rejects a repeated move" do
    pro, starter, plus = Plan.ordered.to_a
    starter.update!(offered: false)
    original_positions = Plan.ordered.pluck(:position)
    other_fields = Plan.all.index_by(&:key).transform_values { |plan| plan.attributes.except("position", "updated_at") }
    original_timestamp = 1.day.ago.change(usec: 0)
    Plan.update_all(updated_at: original_timestamp)

    admin_post "/admin/plans/starter/move", direction: "up", neighbor_key: "pro"
    assert_response :see_other
    assert_redirected_to "/admin/plans"
    assert_equal %w[starter pro plus], Plan.ordered.pluck(:key)
    assert_equal original_positions, Plan.ordered.pluck(:position)
    assert_equal other_fields, Plan.all.index_by(&:key).transform_values { |plan| plan.attributes.except("position", "updated_at") }
    assert_equal original_timestamp, plus.reload.updated_at
    assert_operator pro.reload.updated_at, :>, original_timestamp
    assert_operator starter.reload.updated_at, :>, original_timestamp
    assert_equal [[nil, "plan_position"]] * 2, plan_changes

    assert_no_changes -> { Plan.ordered.pluck(:key, :position, :updated_at) } do
      admin_post "/admin/plans/starter/move", direction: "up", neighbor_key: "pro"
      assert_response :see_other
    end
    follow_redirect!
    assert_select "[role=status]", /list changed/i
    assert_equal [[nil, "plan_position"]] * 2, plan_changes
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "moving across a tie renumbers in the exchanged order and audits only changed positions" do
    Plan.update_all(position: 2)
    assert_equal %w[plus pro starter], Plan.ordered.pluck(:key)

    admin_post "/admin/plans/plus/move", direction: "down", neighbor_key: "pro"
    assert_response :see_other
    assert_equal [["pro", 1], ["plus", 2], ["starter", 3]], Plan.ordered.pluck(:key, :position)
    assert_equal [[nil, "plan_position"]] * 2, plan_changes
  end

  test "a move keeps tied slots when the key order still produces the intended swap" do
    Plan.where(key: %w[plus starter]).update_all(position: -4)
    Plan.where(key: "pro").update_all(position: 99)
    assert_equal %w[plus starter pro], Plan.ordered.pluck(:key)

    admin_post "/admin/plans/starter/move", direction: "down", neighbor_key: "pro"
    assert_response :see_other
    assert_equal [["plus", -4], ["pro", -4], ["starter", 99]], Plan.ordered.pluck(:key, :position)
    assert_equal [[nil, "plan_position"]] * 2, plan_changes
  end

  test "move rejects invalid targets and malformed or unauthenticated submissions" do
    post "/admin/plans/pro/move", params: { direction: "down", neighbor_key: "starter" }
    assert_response :unprocessable_entity
    admin_post "/admin/plans/unknown/move", direction: "down", neighbor_key: "starter"
    assert_response :not_found
    [
      { direction: "sideways", neighbor_key: "starter" },
      { direction: ["down"], neighbor_key: "starter" },
      { direction: "down", neighbor_key: "Bad Key" },
      { direction: "down" }
    ].each do |input|
      admin_post "/admin/plans/pro/move", **input
      assert_response :bad_request
    end
    admin_post "/admin/plans/pro/move", direction: "up", neighbor_key: "starter"
    assert_response :see_other
    assert_equal %w[pro starter plus], Plan.ordered.pluck(:key)
    assert_empty plan_changes
    reset!
    sign_in(account("member@example.test"))
    post "/admin/plans/pro/move", params: { direction: "down", neighbor_key: "starter" }
    assert_response :forbidden
  end

  test "a stale form preserves a moved position unless it tried to change the number" do
    plus = Plan.find_by!(key: "plus")
    original_position = plus.position.to_s
    get "/admin/plans/plus/edit"
    assert_select "input[name='plan[original_position]'][value=?]", original_position

    admin_post "/admin/plans/plus/move", direction: "up", neighbor_key: "starter"
    assert_response :see_other
    moved_position = plus.reload.position

    admin_patch "/admin/plans/plus", plan: { name: "Plus+", position: original_position, original_position: original_position }
    assert_response :see_other
    assert_equal ["Plus+", moved_position], plus.reload.values_at(:name, :position)

    admin_patch "/admin/plans/plus", plan: { name: "Wrong", position: "9", original_position: original_position }
    assert_response :unprocessable_entity
    assert_select "#error-position", /reopen/i
    assert_equal ["Plus+", moved_position], plus.reload.values_at(:name, :position)
    assert_equal %w[plan_position plan_position plan_name], plan_changes.map(&:last)

    admin_patch "/admin/plans/plus", plan: { position: "9", original_position: moved_position.to_s }
    assert_response :see_other
    assert_equal 9, plus.reload.position
  end

  test "a stale form with an unchanged position can retry after fixing a validation error" do
    original_position = Plan.find_by!(key: "plus").position.to_s
    admin_post "/admin/plans/plus/move", direction: "up", neighbor_key: "starter"
    moved_position = Plan.find_by!(key: "plus").position.to_s

    admin_patch "/admin/plans/plus", plan: { name: "", position: original_position, original_position: original_position }
    assert_response :unprocessable_entity
    assert_select "#error-name", /blank/
    position_fields = %w[position original_position].index_with do |field|
      css_select("input[name='plan[#{field}]']").first["value"]
    end
    assert_equal [moved_position, moved_position], position_fields.values

    admin_patch "/admin/plans/plus", plan: position_fields.merge("name" => "Plus+")
    assert_response :see_other
    assert_equal ["Plus+", moved_position.to_i], Plan.find_by!(key: "plus").values_at(:name, :position)
    assert_equal %w[plan_position plan_position plan_name], plan_changes.map(&:last)
  end

  test "an unchanged position is never written when a move happens during Stripe validation" do
    plus = Plan.find_by!(key: "plus")
    plus.update!(position: 9)
    stub_stripe(:get, "/prices/price_test_plus_2") do
      plus.update!(position: 2)
      { id: "price_test_plus_2", object: "price", active: true, type: "recurring", unit_amount: 2500,
        currency: "usd", recurring: { interval: "month", interval_count: 1, usage_type: "licensed" } }
    end

    admin_patch "/admin/plans/plus", plan: { position: "3", original_position: "3", stripe_price_id: "price_test_plus_2" }
    assert_response :see_other
    assert_equal [2, "price_test_plus_2"], plus.reload.values_at(:position, :stripe_price_id)
    assert_equal %w[plan_amount_cents plan_stripe_price_id], plan_changes.map(&:last).sort
  end

  test "numeric edits compare with the locked position even if it changed during Stripe validation" do
    plus = Plan.find_by!(key: "plus")
    stub_stripe(:get, "/prices/price_test_plus_2") do
      # Simulate a concurrent write between the controller's read and lock.
      plus.update!(position: 9)
      { id: "price_test_plus_2", object: "price", active: true, type: "recurring", unit_amount: 2500,
        currency: "usd", recurring: { interval: "month", interval_count: 1, usage_type: "licensed" } }
    end

    admin_patch "/admin/plans/plus", plan: { position: "3", original_position: "9", stripe_price_id: "price_test_plus_2" }
    assert_response :see_other
    assert_equal [3, "price_test_plus_2"], plus.reload.values_at(:position, :stripe_price_id)
    assert_includes plan_changes, [nil, "plan_position"]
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

  test "a shilling Price, which Stripe carries in hundredths, gives the plan its amount in whole shillings" do
    stripe_price("price_test_team", amount: 500_000, currency: "ugx")
    admin_post "/admin/plans", plan: FORM.merge(key: "team")
    assert_redirected_to "/admin/plans"
    plan = Plan.find_by!(key: "team")
    assert_equal [5000, "ugx", "5000 UGX a month"], [plan.amount_cents, plan.currency, plan.price_text]
  end

  test "saving a plan reads its unchanged Price again and stores a UGX amount kept from before in whole shillings" do
    Plan.find_by!(key: "plus").update_columns(amount_cents: 500_000, currency: "ugx")
    stripe_price("price_test_plus", amount: 500_000, currency: "ugx")
    admin_patch "/admin/plans/plus", plan: { name: "Plus" }
    assert_redirected_to "/admin/plans"
    plan = Plan.find_by!(key: "plus")
    assert_equal [5000, "ugx", "price_test_plus", [], "5000 UGX a month"],
      [plan.amount_cents, plan.currency, plan.stripe_price_id, plan.former_stripe_price_ids, plan.price_text]
    assert_equal %w[plan_amount_cents], plan_changes.map(&:last)
  end

  test "a Price is written whole: another save while Stripe answers cannot leave its amount on this Price" do
    # Plus is $20 (2000); a 2,000 UGX Price also converts to 2000. While
    # Stripe answers for it, another admin moves Plus to a $7 Price.
    stub_stripe(:get, "/prices/price_test_shilling") do
      Plan.where(key: "plus").update_all(stripe_price_id: "price_test_seven", amount_cents: 700, currency: "usd")
      { id: "price_test_shilling", object: "price", active: true, type: "recurring", unit_amount: 200_000, currency: "ugx",
        recurring: { interval: "month", interval_count: 1, usage_type: "licensed" } }
    end
    admin_patch "/admin/plans/plus", plan: { stripe_price_id: "price_test_shilling" }
    assert_redirected_to "/admin/plans"
    assert_equal ["price_test_shilling", "ugx", 2000],
      Plan.where(key: "plus").pick(:stripe_price_id, :currency, :amount_cents)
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

    # Saving with the same Price reads it again, so its current amount is kept.
    admin_patch "/admin/plans/plus", plan: FORM.except(:position).merge(name: "Plus+", stripe_price_id: "price_test_plus_2")
    assert_redirected_to "/admin/plans"
    assert_requested read, times: 2
    assert_equal [2500, ["price_test_plus"]], plan.reload.values_at(:amount_cents, :former_stripe_price_ids)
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
    assert_select "label[for=plan_amount_cents]", "Amount, in hundredths of the currency"
    assert_select "#amount-help", "Enter whole units instead for BIF, CLP, DJF, GNF, JPY, KMF, KRW, MGA, PYG, RWF, UGX, VND, " \
      "VUV, XAF, XOF, and XPF: ¥500 is 500. Every other currency takes hundredths, ISK included: $7.50 is 750 and 500 ISK is 50000."
    assert_equal [100, 1], [Plan.minor_units_per_major("isk"), Plan.minor_units_per_major("jpy")]
    admin_post "/admin/plans", plan: FORM.merge(key: "isk_team", amount_cents: "50000", currency: "ISK")
    assert_equal "500 ISK a month", Plan.find_by!(key: "isk_team").price_text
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
