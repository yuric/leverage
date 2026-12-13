# FR-216. Ordered owner settings are erasable content, outside the event log.
class AddProjectBuildCommands < ActiveRecord::Migration[8.1]
  def change
    add_column :projects, :build_commands, :text, array: true, default: [], null: false
  end
end
