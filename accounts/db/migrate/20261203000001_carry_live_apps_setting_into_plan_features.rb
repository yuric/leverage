# The plan features migration (20261202000004) seeded every Hosted apps
# count from the contract's defaults and left the earlier live apps per
# account setting in `settings`, unread. A value above 1 set there was
# dropped, although it applied to every account. This carries it forward.
#
# For each Hosted apps row that still holds its seeded default and was never
# saved since (created_at equals updated_at, so an admin's edit, even back to
# the default, is kept), the count becomes the setting's value if that is
# larger. It never lowers a count, never touches another feature, and leaves
# the setting's row in place. It does nothing without that row. Running it
# again changes nothing. Forward only: there is no down.
class CarryLiveAppsSettingIntoPlanFeatures < ActiveRecord::Migration[8.1]
  SETTING = "live_apps_per_account"
  # The Hosted apps count seeded for No subscription (nil) and each plan.
  SEEDED = {
    nil => 1, "starter" => 1, "plus" => 1, "pro" => 10
  }.freeze

  def up
    carry_over
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "the counts carried over cannot be told from edited ones"
  end

  def carry_over
    value = connection.select_value("SELECT value FROM settings WHERE id = #{connection.quote(SETTING)}")
    return if value.nil?

    value = value.to_i
    rows = connection.select_rows(<<~SQL)
      SELECT id, plan_key, max_count FROM plan_features
      WHERE feature = 'hosted_apps' AND max_count IS NOT NULL AND created_at = updated_at
    SQL
    rows.each do |id, plan_key, max_count|
      # A plan with no default of its own was seeded with No subscription's.
      seeded = SEEDED.fetch(plan_key) { SEEDED.fetch(nil) }
      next unless max_count == seeded && value > max_count

      execute "UPDATE plan_features SET max_count = #{value} WHERE id = #{id.to_i}"
    end
  end
end
