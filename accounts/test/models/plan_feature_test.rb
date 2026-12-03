require "test_helper"
require Rails.root.join("db/migrate/20261202000004_create_plan_features")

# What each plan, and No subscription, unlocks (FR-189 to FR-192, FR-196;
# docs/subscription/plan-features.md).
class PlanFeatureTest < ActiveSupport::TestCase
  include StripeStub

  def subscribe(user, plan, status: "active", **attributes)
    Subscription.create!({ user: user, livemode: false, plan: plan, status: status, stripe_created_at: Time.current,
      stripe_subscription_id: "sub_#{SecureRandom.hex(4)}", current_period_end: 1.month.from_now }.merge(attributes))
  end

  def owner = @owner ||= User.create!(email_address: "owner@example.test", password: "a synthetic passphrase", verified_at: Time.current)

  def limits(features) = features.transform_values { |settings| settings.values_at(:enabled, :limit) }

  test "the catalog is the contract's list, in order, with only the first three counted" do
    assert_equal %w[agents api_tokens hosted_apps chat analytics imaginarium], PlanFeature::KEYS
    assert_equal ["Agents", "API tokens", "Hosted apps", "Chat and delegation", "Analytics", "Imaginarium"],
      PlanFeature::CATALOG.map(&:name)
    assert_equal [true, true, true, false, false, false], PlanFeature::CATALOG.map(&:counted?)
  end

  test "the migration seeds the contract's defaults for No subscription and each plan that exists, once" do
    PlanFeature.delete_all
    migration = CreatePlanFeatures.new
    migration.verbose = false
    migration.seed_features
    assert_equal 24, PlanFeature.count
    assert_equal({ "agents" => [true, 3], "api_tokens" => [true, 1], "hosted_apps" => [true, 1],
      "chat" => [false, nil], "analytics" => [false, nil], "imaginarium" => [true, nil] },
      PlanFeature.where(plan_key: nil).to_h { |row| [row.feature, [row.enabled, row.max_count]] })
    assert_equal CreatePlanFeatures::DEFAULTS, PlanFeature::DEFAULTS, "the model's copy and the migration's agree"
    PlanFeature.find_by!(plan_key: "pro", feature: "agents").update!(max_count: 99)
    migration.seed_features
    assert_equal 24, PlanFeature.count
    assert_equal 99, PlanFeature.find_by!(plan_key: "pro", feature: "agents").max_count, "existing rows are left as they are"
  end

  test "the migration seeds only the plans that exist" do
    PlanFeature.delete_all
    Plan.where(key: "starter").delete_all
    migration = CreatePlanFeatures.new
    migration.verbose = false
    migration.seed_features
    assert_equal [nil, "plus", "pro"], PlanFeature.distinct.pluck(:plan_key).sort_by(&:to_s)
    assert_equal 18, PlanFeature.count
  end

  test "the migration gives a plan it has no defaults for the features of No subscription" do
    PlanFeature.delete_all
    Plan.insert_all!([{ key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month",
      support: "Email", position: 9, offered: false, created_at: Time.current, updated_at: Time.current }])
    migration = CreatePlanFeatures.new
    migration.verbose = false
    migration.seed_features
    assert_equal PlanFeature.where(plan_key: nil).to_h { |row| [row.feature, [row.enabled, row.max_count]] },
      PlanFeature.where(plan_key: "team").to_h { |row| [row.feature, [row.enabled, row.max_count]] }
    assert_equal 1, PlanFeature.live_apps_limit(owner.tap { |user| subscribe(user, "team") }),
      "a plan that existed before the migration is not unlimited"
  end

  test "the seeds give a database loaded from the schema No subscription's features and each plan's, once" do
    PlanFeature.delete_all
    load Rails.root.join("db/seeds.rb")
    assert_equal 24, PlanFeature.count
    assert_equal 1, PlanFeature.live_apps_limit(owner), "a fresh database is not unlimited"
    PlanFeature.find_by!(plan_key: nil, feature: "agents").update!(max_count: 7)
    load Rails.root.join("db/seeds.rb")
    assert_equal 24, PlanFeature.count
    assert_equal 7, PlanFeature.find_by!(plan_key: nil, feature: "agents").max_count, "existing rows are left as they are"
  end

  test "rows are unique for a plan and for No subscription, and counts are positive whole numbers" do
    refused = ->(error, &block) { assert_raises(error) { PlanFeature.transaction(requires_new: true, &block) } }
    refused.call(ActiveRecord::RecordNotUnique) { PlanFeature.insert_all!([{ plan_key: nil, feature: "agents" }]) }
    refused.call(ActiveRecord::RecordNotUnique) { PlanFeature.insert_all!([{ plan_key: "plus", feature: "agents" }]) }
    refused.call(ActiveRecord::InvalidForeignKey) { PlanFeature.insert_all!([{ plan_key: "no_such", feature: "agents" }]) }
    refused.call(ActiveRecord::StatementInvalid) { PlanFeature.where(plan_key: "plus", feature: "agents").update_all(max_count: 0) }
    refute PlanFeature.new(plan_key: "plus", feature: "bogus").valid?
    refute PlanFeature.new(plan_key: "plus", feature: "agents", max_count: 0).valid?
    refute PlanFeature.new(plan_key: "plus", feature: "agents", max_count: 1.5).valid?
    refute PlanFeature.new(plan_key: "plus", feature: "chat", max_count: 2).valid?, "a feature that is not counted has no count"
  end

  test "an owner with no subscription, an ended one or one without a plan has the features of No subscription" do
    none = { "agents" => [true, 3], "api_tokens" => [true, 1], "hosted_apps" => [true, 1], "chat" => [false, nil],
      "analytics" => [false, nil], "imaginarium" => [true, nil] }
    assert_equal none, limits(PlanFeature.for_user(owner))
    subscription = subscribe(owner, "pro", status: "canceled")
    assert_equal none, limits(PlanFeature.for_user(owner)), "a subscription that ended"
    subscription.update!(status: "incomplete")
    assert_equal none, limits(PlanFeature.for_user(owner)), "one never paid"
    subscription.update!(status: "active", plan: nil)
    assert_equal none, limits(PlanFeature.for_user(owner))
  end

  test "active, payment due and cancelled-not-yet-ended subscriptions have their plan's features, retired plans included" do
    Plan.find_by!(key: "starter").update!(offered: false)
    subscription = subscribe(owner, "starter")
    assert_equal [true, 5], PlanFeature.for_user(owner)["agents"].values_at(:enabled, :limit)
    subscription.update!(plan: "plus", status: "past_due", payment_due_by: 3.days.from_now, first_failed_at: Time.current)
    assert_equal [true, 8], PlanFeature.for_user(owner)["agents"].values_at(:enabled, :limit), "payment due"
    subscription.update!(status: "active", payment_due_by: nil, cancel_at_period_end: true)
    assert_equal [true, 8], PlanFeature.for_user(owner)["agents"].values_at(:enabled, :limit), "cancelled, not yet ended"
    assert_equal [true, nil], PlanFeature.for_user(owner)["chat"].values_at(:enabled, :limit)
    subscription.update!(status: "canceled")
    assert_equal [true, 3], PlanFeature.for_user(owner)["agents"].values_at(:enabled, :limit), "after its end"
  end

  test "a cancelled subscription past its end has No subscription's features before Stripe says it ended" do
    subscription = subscribe(owner, "pro", cancel_at_period_end: true, current_period_end: 1.minute.from_now)
    assert_equal 10, PlanFeature.live_apps_limit(owner)
    subscription.update!(current_period_end: 1.second.ago)
    assert_equal 1, PlanFeature.live_apps_limit(owner), "the period ended while the status is still active"
    subscription.update!(cancel_at_period_end: false, cancel_at: 1.second.ago, current_period_end: 1.month.from_now)
    assert_equal 1, PlanFeature.live_apps_limit(owner), "a cancel_at that has passed"
    subscription.update!(cancel_at: nil, current_period_end: 1.second.ago)
    assert_equal 10, PlanFeature.live_apps_limit(owner), "a renewing subscription waits for Stripe's renewal"
  end

  test "a feature that is off answers no limit and keeps its count, and a missing row is on and unlimited" do
    PlanFeature.find_by!(plan_key: "plus", feature: "agents").update!(enabled: false)
    resolved = PlanFeature.resolve("plus")
    assert_equal({ enabled: false, limit: nil }, resolved["agents"])
    assert_equal 8, PlanFeature.find_by!(plan_key: "plus", feature: "agents").max_count
    PlanFeature.find_by!(plan_key: "plus", feature: "agents").update!(enabled: true)
    assert_equal({ enabled: true, limit: 8 }, PlanFeature.resolve("plus")["agents"])
    PlanFeature.where(plan_key: "plus").delete_all
    assert_equal PlanFeature::KEYS, PlanFeature.resolve("plus").keys
    assert PlanFeature.resolve("plus").values.all? { |settings| settings == { enabled: true, limit: nil } }
    assert PlanFeature.resolve("no_such").values.all? { |settings| settings == { enabled: true, limit: nil } }
  end

  test "feature lines read as the contract words them" do
    lines = ->(rows) { PlanFeature.lines(PlanFeature.resolve("plus", { "plus" => rows.transform_values { |(enabled, count)| PlanFeature.new(enabled: enabled, max_count: count) } })) }
    base = PlanFeature::KEYS.index_with { [false, nil] }
    assert_equal [], lines.call(base)
    assert_equal ["1 agent"], lines.call(base.merge("agents" => [true, 1]))
    assert_equal ["Up to 3 agents"], lines.call(base.merge("agents" => [true, 3]))
    assert_equal ["Unlimited agents"], lines.call(base.merge("agents" => [true, nil]))
    assert_equal ["1 API token"], lines.call(base.merge("api_tokens" => [true, 1]))
    assert_equal ["Up to 5 API tokens"], lines.call(base.merge("api_tokens" => [true, 5]))
    assert_equal ["Unlimited API tokens"], lines.call(base.merge("api_tokens" => [true, nil]))
    assert_equal ["1 hosted app"], lines.call(base.merge("hosted_apps" => [true, 1]))
    assert_equal ["10 hosted apps"], lines.call(base.merge("hosted_apps" => [true, 10]))
    assert_equal ["Unlimited hosted apps"], lines.call(base.merge("hosted_apps" => [true, nil]))
    assert_equal ["Chat and delegation", "Analytics", "Imaginarium"],
      lines.call(base.merge("chat" => [true, nil], "analytics" => [true, nil], "imaginarium" => [true, nil]))
    assert_equal ["Up to 3 agents", "1 API token", "1 hosted app", "Imaginarium"], PlanFeature.lines(PlanFeature.resolve(nil))
    assert_equal ["Up to 8 agents", "Up to 5 API tokens", "1 hosted app", "Chat and delegation", "Analytics", "Imaginarium"],
      PlanFeature.lines(PlanFeature.resolve("plus"))
  end

  test "the live apps limit is 0 when off, the count, or the largest 32-bit integer when unlimited" do
    assert_equal 1, PlanFeature.live_apps_limit(owner), "every account has one free hosted app"
    subscription = subscribe(owner, "plus")
    assert_equal 1, PlanFeature.live_apps_limit(owner)
    subscription.update!(plan: "pro")
    assert_equal 10, PlanFeature.live_apps_limit(owner)
    PlanFeature.find_by!(plan_key: "pro", feature: "hosted_apps").update!(max_count: nil)
    assert_equal 2_147_483_647, PlanFeature.live_apps_limit(owner)
    PlanFeature.find_by!(plan_key: "pro", feature: "hosted_apps").update!(enabled: false)
    assert_equal 0, PlanFeature.live_apps_limit(owner)
  end

  test "a new plan copies the features of No subscription, as they are now" do
    PlanFeature.find_by!(plan_key: nil, feature: "agents").update!(max_count: 4)
    PlanFeature.find_by!(plan_key: nil, feature: "chat").update!(enabled: true)
    Plan.create!(key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month", support: "Email", position: 9)
    copied = PlanFeature.where(plan_key: "team").to_h { |row| [row.feature, [row.enabled, row.max_count]] }
    assert_equal PlanFeature.where(plan_key: nil).to_h { |row| [row.feature, [row.enabled, row.max_count]] }, copied
    assert_equal 6, copied.size
    assert_equal [true, 4], copied["agents"]
  end
end
