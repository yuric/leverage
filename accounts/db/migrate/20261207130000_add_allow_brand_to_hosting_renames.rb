class AddAllowBrandToHostingRenames < ActiveRecord::Migration[8.1]
  def change
    # HA-28, AD-19: the admin allowed a part of the prefix to start with a
    # brand, which the hosting service otherwise refuses. The worker sends
    # it again with each retry.
    add_column :hosting_renames, :allow_brand, :boolean, null: false, default: false
  end
end
