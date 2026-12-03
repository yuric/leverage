# What a plan, or No subscription (plan_key nil), unlocks (FR-189, owner
# 2026-12-02; docs/subscription/plan-features.md). The Mac reads these from
# GET /subscription/plans and the hosting service reads the hosted apps
# count as the live apps limit. The list of features is fixed here: a feature
# that needs new code to enforce is a new entry, not an admin setting. A
# missing row means on and unlimited, so an unseeded feature never locks
# anything; the migration fills every row of each plan there, and a new
# plan copies No subscription's.
class PlanFeature < ApplicationRecord
  Feature = Struct.new(:key, :name, :counted, :singular, :plural, :prefix, keyword_init: true) do
    def counted? = counted

    # The line that describes the feature when it is on with this count.
    def line(count)
      return name unless counted?
      return "Unlimited #{plural}" if count.nil?

      count == 1 ? "1 #{singular}" : "#{prefix}#{count} #{plural}"
    end
  end

  CATALOG = [
    Feature.new(key: "agents", name: "Agents", counted: true, singular: "agent", plural: "agents", prefix: "Up to "),
    Feature.new(key: "api_tokens", name: "API tokens", counted: true, singular: "API token", plural: "API tokens", prefix: "Up to "),
    Feature.new(key: "hosted_apps", name: "Hosted apps", counted: true, singular: "hosted app", plural: "hosted apps", prefix: ""),
    Feature.new(key: "chat", name: "Chat and delegation", counted: false),
    Feature.new(key: "analytics", name: "Analytics", counted: false),
    Feature.new(key: "imaginarium", name: "Imaginarium", counted: false)
  ].freeze
  KEYS = CATALOG.map(&:key).freeze
  # The live apps limit of an unlimited hosted apps count: the largest
  # 32-bit integer (FR-196).
  UNLIMITED_LIVE_APPS = 2_147_483_647
  MAX_COUNT = 2_147_483_647
  # What a feature is when no row says: on and unlimited.
  OPEN = { enabled: true, limit: nil }.freeze

  # feature key => [enabled, count] for No subscription (nil) and each
  # plan. The migration holds its own copy; a test keeps them equal.
  DEFAULTS = {
    nil => { "agents" => [true, 3], "api_tokens" => [true, 1], "hosted_apps" => [true, 1],
             "chat" => [false, nil], "analytics" => [false, nil], "imaginarium" => [true, nil] },
    "starter" => { "agents" => [true, 5], "api_tokens" => [true, 2], "hosted_apps" => [true, 1],
                   "chat" => [true, nil], "analytics" => [true, nil], "imaginarium" => [true, nil] },
    "plus" => { "agents" => [true, 8], "api_tokens" => [true, 5], "hosted_apps" => [true, 1],
                "chat" => [true, nil], "analytics" => [true, nil], "imaginarium" => [true, nil] },
    "pro" => { "agents" => [true, nil], "api_tokens" => [true, nil], "hosted_apps" => [true, 10],
               "chat" => [true, nil], "analytics" => [true, nil], "imaginarium" => [true, nil] }
  }.freeze

  belongs_to :plan, foreign_key: :plan_key, primary_key: :key, optional: true, inverse_of: false

  validates :feature, inclusion: { in: KEYS }
  validates :max_count, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_COUNT }, allow_nil: true
  validate :count_only_when_counted

  def self.feature(key) = CATALOG.find { |entry| entry.key == key }

  # Every row, once: { plan key or nil => { feature key => row } }.
  def self.table
    all.group_by(&:plan_key).transform_values { |rows| rows.index_by(&:feature) }
  end

  # The features of one plan (nil is No subscription), every feature of the
  # catalog in order: { key => { enabled:, limit: } }. A feature that is off
  # answers a nil limit; a feature with no row is on and unlimited.
  def self.resolve(plan_key, table = self.table)
    rows = table[plan_key] || {}
    CATALOG.to_h do |entry|
      row = rows[entry.key]
      settings = if row.nil?
        OPEN
      else
        { enabled: row.enabled, limit: (row.max_count if row.enabled && entry.counted?) }
      end
      [entry.key, settings]
    end
  end

  # The words for the features that are on, in the catalog's order.
  def self.lines(resolved)
    CATALOG.filter_map { |entry| entry.line(resolved[entry.key][:limit]) if resolved[entry.key][:enabled] }
  end

  # The plan whose features an owner has: that of a subscription that is
  # active, payment due, or cancelled but not yet ended (the states the app
  # shows, Subscription#state); otherwise No subscription, which is nil.
  # A cancelled subscription whose end has passed is ended, as the Mac
  # reads it, even before Stripe's last event arrives.
  def self.plan_key_for(user)
    subscription = Subscription.for(user)
    return unless subscription&.plan && Subscription::SHOWN.include?(subscription.status)

    ends = (subscription.cancel_at || subscription.current_period_end) if subscription.ending?
    subscription.plan unless ends && ends <= Time.current
  end

  def self.for_user(user) = resolve(plan_key_for(user))

  # The live apps limit of an account (FR-196): 0 when Hosted apps is off,
  # the largest 32-bit integer when it is unlimited.
  def self.live_apps_limit(user)
    hosted = for_user(user).fetch("hosted_apps")
    return 0 unless hosted[:enabled]

    hosted[:limit] || UNLIMITED_LIVE_APPS
  end

  # Creates each default row that is missing, for No subscription and each
  # plan; a plan with no defaults here gets No subscription's. What
  # db/seeds.rb runs on a database loaded from the schema.
  def self.seed_defaults!
    now = Time.current
    rows = ([nil] + Plan.pluck(:key)).flat_map do |plan_key|
      DEFAULTS.fetch(plan_key) { DEFAULTS.fetch(nil) }.map do |feature, (enabled, count)|
        { plan_key: plan_key, feature: feature, enabled: enabled, max_count: count, created_at: now, updated_at: now }
      end
    end
    insert_all(rows)
  end

  # A new plan starts with the features of No subscription (FR-189).
  def self.copy_defaults_to(plan_key)
    now = Time.current
    rows = where(plan_key: nil).map do |row|
      { plan_key: plan_key, feature: row.feature, enabled: row.enabled, max_count: row.max_count, created_at: now, updated_at: now }
    end
    insert_all(rows) if rows.any?
  end

  private

  def count_only_when_counted
    entry = self.class.feature(feature)
    errors.add(:max_count, "applies only to a counted feature") if entry && !entry.counted? && !max_count.nil?
  end
end
