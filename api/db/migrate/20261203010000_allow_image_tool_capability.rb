# FR-038: a seat may declare that it has an image tool, so that a picture
# prompt held under no_image_tool can go on.
class AllowImageToolCapability < ActiveRecord::Migration[8.1]
  def change
    remove_check_constraint :seat_capabilities, "capability IN ('mention', 'propose_solutions')",
      name: "seat_capabilities_kind"
    add_check_constraint :seat_capabilities, "capability IN ('mention', 'propose_solutions', 'image_tool')",
      name: "seat_capabilities_kind"
  end
end
