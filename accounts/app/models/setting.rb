class Setting < ApplicationRecord
  validates :value, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 2_147_483_647 }

  def self.live_apps_per_account
    find_by(id: "live_apps_per_account")&.value || 1
  end

  def self.set_live_apps_per_account!(session, value)
    AdminChange.authorized(session) do |actor|
      setting = find_or_initialize_by(id: "live_apps_per_account")
      previous = setting.value || 1
      setting.value = value
      setting.save!
      AdminChange.record!(actor, nil, setting.id) if setting.value != previous
      setting
    end
  end
end
