# What each plan, and No subscription, unlocks (FR-189, owner 2026-12-02):
# one row for each plan (or none) and feature, with whether it is on and,
# for a counted feature, its count (null is unlimited). The feature list is
# fixed in code (PlanFeature::CATALOG); the defaults below are the
# contract's (docs/subscription/plan-features.md). A feature turned off keeps
# its count. Only the plans that exist get rows; a plan with no defaults here
# gets those of No subscription, as a new plan does. The earlier single live
# apps per account setting stays in `settings`, which nothing reads any more.
class CreatePlanFeatures < ActiveRecord::Migration[8.1]
  # feature => [enabled, count] for No subscription (key nil) and each plan.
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

  def up
    create_table :plan_features do |t|
      t.string :plan_key
      t.string :feature, null: false
      t.boolean :enabled, null: false, default: true
      t.integer :max_count
      t.timestamps
      t.check_constraint "max_count IS NULL OR max_count > 0", name: "positive_feature_count"
      t.index [:plan_key, :feature], unique: true, where: "plan_key IS NOT NULL", name: "index_plan_features_on_plan_and_feature"
      t.index :feature, unique: true, where: "plan_key IS NULL", name: "index_plan_features_on_feature_without_plan"
    end
    add_foreign_key :plan_features, :plans, column: :plan_key, primary_key: :key
    seed_features
  end

  def down
    drop_table :plan_features
  end

  # Creates each row that is not there yet, for No subscription and for
  # each of the plans that exist: a plan with no defaults of its own gets
  # those of No subscription.
  def seed_features
    keys = connection.select_values("SELECT key FROM plans ORDER BY key")
    ([nil] + keys).each do |plan_key|
      features = DEFAULTS.fetch(plan_key) { DEFAULTS.fetch(nil) }
      features.each do |feature, (enabled, count)|
        values = [plan_key, feature, enabled, count].map { |value| connection.quote(value) }
        execute <<~SQL
          INSERT INTO plan_features (plan_key, feature, enabled, max_count, created_at, updated_at)
          VALUES (#{values.join(', ')}, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
          ON CONFLICT DO NOTHING
        SQL
      end
    end
  end
end
