require "test_helper"

# GET /subscription/plans: the plans the Mac shows (owner, 2026-12-02).
class SubscriptionPlansTest < ActionDispatch::IntegrationTest
  include StripeStub

  def plans
    response.parsed_body.fetch("plans")
  end

  test "every plan in display order, retired ones included, with no Stripe ids or timestamps" do
    Plan.create!(key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month", includes: %w[Seats Audit],
      support: "Email support", position: 1, stripe_price_id: "price_test_team")
    Plan.find_by!(key: "plus").update!(offered: false, stripe_price_id: "price_test_plus_2")
    get "/subscription/plans"
    assert_response :success
    assert_equal "no-cache", response.headers["Cache-Control"]
    assert_equal %w[pro team starter plus], plans.map { |plan| plan["key"] }
    assert_equal({ "key" => "pro", "name" => "Pro", "amount_cents" => 10_000, "currency" => "usd", "interval" => "month",
      "includes" => ["Everything in Leverage"], "support" => "Private email support, answered within one business day",
      "offered" => true }, plans.first.slice(*Plan::PUBLIC))
    assert_equal [true, true, true, false], plans.map { |plan| plan["offered"] }
    assert_equal %w[Seats Audit], plans.second["includes"]
    plans.each { |plan| assert_equal (Plan::PUBLIC + %w[minor_units_per_major features feature_lines]).sort, plan.keys.sort }
    refute_match(/price_|created_at|updated_at|position/, response.body)
  end

  test "the catalog gives the conversion used by the admin price" do
    starter = Plan.find_by!(key: "starter")
    starter.update!(amount_cents: 750, currency: "jpy")

    get "/subscription/plans"

    assert_response :success
    yen = plans.find { |plan| plan["key"] == "starter" }
    assert_equal [750, "jpy", 1], yen.values_at("amount_cents", "currency", "minor_units_per_major")
    assert_equal "¥750 a month", starter.price_text
    dollars = plans.find { |plan| plan["key"] == "plus" }
    assert_equal [2000, "usd", 100], dollars.values_at("amount_cents", "currency", "minor_units_per_major")
  end

  test "no credential is needed, a bearer is ignored, and it answers with billing off" do
    get "/subscription/plans", headers: { "Authorization" => "Bearer not-a-session", "Accept" => "application/json" }
    assert_response :success
    assert_equal 3, plans.size
    ENV.delete("STRIPE_SECRET_KEY")
    Plan.update_all(stripe_price_id: nil)
    refute Billing.configured?
    get "/subscription/plans"
    assert_response :success
    assert_equal %w[pro starter plus], plans.map { |plan| plan["key"] }
    assert_not_requested :any, /api\.stripe\.com/
  end

  test "the answer lists every feature in order, and each plan's and No subscription's settings and lines" do
    get "/subscription/plans"
    body = response.parsed_body
    assert_equal [["agents", "Agents", true], ["api_tokens", "API tokens", true], ["hosted_apps", "Hosted apps", true],
      ["chat", "Chat and delegation", false], ["analytics", "Analytics", false], ["imaginarium", "Imaginarium", false]],
      body["features"].map { |feature| feature.values_at("key", "name", "counted") }
    assert_equal %w[counted key name], body["features"].first.keys.sort
    assert_equal PlanFeature::KEYS, body["features"].map { |feature| feature["key"] }
    assert_equal %w[features no_subscription plans], body.keys.sort

    none = body["no_subscription"]
    assert_equal %w[feature_lines features], none.keys.sort
    assert_equal PlanFeature::KEYS, none["features"].keys, "every feature, in order"
    assert_equal({ "enabled" => true, "limit" => 3 }, none["features"]["agents"])
    assert_equal({ "enabled" => true, "limit" => 1 }, none["features"]["api_tokens"])
    assert_equal({ "enabled" => true, "limit" => 1 }, none["features"]["hosted_apps"])
    assert_equal({ "enabled" => false, "limit" => nil }, none["features"]["chat"])
    assert_equal({ "enabled" => true, "limit" => nil }, none["features"]["imaginarium"])
    assert_equal ["Up to 3 agents", "1 API token", "1 hosted app", "Imaginarium"], none["feature_lines"]

    plus = plans.find { |plan| plan["key"] == "plus" }
    assert_equal ["Up to 8 agents", "Up to 5 API tokens", "1 hosted app", "Chat and delegation", "Analytics", "Imaginarium"],
      plus["feature_lines"]
    assert_equal({ "enabled" => true, "limit" => 8 }, plus["features"]["agents"])
    assert_equal({ "enabled" => true, "limit" => nil }, plus["features"]["chat"], "a feature that is not counted has no limit")
    pro = plans.find { |plan| plan["key"] == "pro" }
    assert_equal({ "enabled" => true, "limit" => nil }, pro["features"]["agents"], "unlimited is null")
    assert_equal ["Unlimited agents", "Unlimited API tokens", "10 hosted apps", "Chat and delegation", "Analytics", "Imaginarium"],
      pro["feature_lines"]
    starter = plans.find { |plan| plan["key"] == "starter" }
    assert_equal ["Up to 5 agents", "Up to 2 API tokens", "1 hosted app", "Chat and delegation", "Analytics", "Imaginarium"], starter["feature_lines"]
    plans.each { |plan| assert_equal (Plan::PUBLIC + %w[minor_units_per_major features feature_lines]).sort, plan.keys.sort }
  end

  test "a feature turned off keeps its count in the database and is left out of the lines" do
    PlanFeature.find_by!(plan_key: "plus", feature: "agents").update!(enabled: false)
    get "/subscription/plans"
    plus = plans.find { |plan| plan["key"] == "plus" }
    assert_equal({ "enabled" => false, "limit" => nil }, plus["features"]["agents"])
    refute(plus["feature_lines"].any? { |line| line.include?("agent") })
    assert_equal 8, PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count
  end

  test "a new plan answers the features of No subscription and the answer reads the features once" do
    Plan.create!(key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month", support: "Email", position: 9)
    queries = []
    all = []
    callback = lambda do |*, payload|
      all << payload[:sql]
      queries << payload[:sql] if payload[:sql].include?("plan_features")
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get "/subscription/plans" }
    assert_equal 1, queries.size
    assert_operator all.index { |sql| sql.include?('FROM "plans"') }, :<, all.index(queries.first),
      "the plans are read before their features, so a plan created in between has its rows"
    team = plans.find { |plan| plan["key"] == "team" }
    assert_equal response.parsed_body["no_subscription"]["features"], team["features"]
  end
end
