require "test_helper"
require Rails.root.join("db/migrate/20261203000001_carry_live_apps_setting_into_plan_features")

# The earlier live apps per account setting applied to every account. The
# plan features migration left its row in `settings` and read it no more, so
# a value above 1 was dropped; this migration carries it into the Hosted
# apps counts that nobody has edited (FR-189, FR-196).
class CarryLiveAppsSettingTest < ActiveSupport::TestCase
  def connection = ActiveRecord::Base.connection

  def carry(value)
    connection.execute("DELETE FROM settings")
    connection.execute("INSERT INTO settings (id, value) VALUES ('live_apps_per_account', #{value.to_i})") unless value.nil?
    migration = CarryLiveAppsSettingIntoPlanFeatures.new
    migration.verbose = false
    migration.carry_over
  end

  def counts = PlanFeature.where(feature: "hosted_apps").to_h { |row| [row.plan_key, row.max_count] }

  test "the seeded counts it compares with are the ones the first migration seeded" do
    seeded = CreatePlanFeatures::DEFAULTS.transform_values { |features| features.fetch("hosted_apps").last }
    assert_equal seeded, CarryLiveAppsSettingIntoPlanFeatures::SEEDED
  end

  test "a value above every default raises each count and the setting's row stays" do
    carry(25)
    assert_equal({ nil => 25, "starter" => 25, "plus" => 25, "pro" => 25 }, counts)
    assert_equal 25, connection.select_value("SELECT value FROM settings WHERE id = 'live_apps_per_account'")
  end

  test "a value between the defaults never lowers a higher count" do
    carry(4)
    assert_equal({ nil => 4, "starter" => 4, "plus" => 4, "pro" => 10 }, counts)
  end

  test "the default value, or no setting row, changes nothing" do
    [1, nil].each do |value|
      carry(value)
      assert_equal({ nil => 1, "starter" => 1, "plus" => 1, "pro" => 10 }, counts)
    end
  end

  test "a count an admin saved, even back to the default, or turned off, is left alone" do
    PlanFeature.find_by!(plan_key: "plus", feature: "hosted_apps").update!(max_count: 3)
    starter = PlanFeature.find_by!(plan_key: "starter", feature: "hosted_apps")
    starter.update!(max_count: 2)
    starter.update!(max_count: 1)
    PlanFeature.find_by!(plan_key: nil, feature: "hosted_apps").update!(enabled: false)
    carry(25)
    assert_equal({ nil => 1, "starter" => 1, "plus" => 3, "pro" => 25 }, counts)
  end

  test "a plan with no defaults of its own that holds No subscription's count follows the setting" do
    Plan.insert_all!([{ key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month",
      support: "Email", position: 9, offered: false, created_at: Time.current, updated_at: Time.current }])
    PlanFeature.copy_defaults_to("team")
    carry(25)
    assert_equal 25, counts["team"]
  end

  test "no other feature changes" do
    before = PlanFeature.where.not(feature: "hosted_apps").order(:id).pluck(:id, :plan_key, :feature, :enabled, :max_count)
    carry(25)
    assert_equal before, PlanFeature.where.not(feature: "hosted_apps").order(:id).pluck(:id, :plan_key, :feature, :enabled, :max_count)
  end

  test "running it twice gives the same counts" do
    carry(25)
    once = counts
    CarryLiveAppsSettingIntoPlanFeatures.new.tap { |migration| migration.verbose = false }.carry_over
    assert_equal once, counts
  end

  test "it has no way back" do
    assert_raises(ActiveRecord::IrreversibleMigration) { CarryLiveAppsSettingIntoPlanFeatures.new.down }
  end
end
