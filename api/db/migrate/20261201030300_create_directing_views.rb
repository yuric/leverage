# FR-149 to FR-153: workspace labels, task memberships and saved views.
class CreateDirectingViews < ActiveRecord::Migration[8.1]
  def change
    add_column :workspaces, :default_views_seeded_at, :timestamptz
    create_labels
    create_task_labels
    create_views
  end

  private

  def create_labels
    create_table :labels, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.text :name, null: false
      t.text :colour, null: false
      t.timestamptz :removed_at

      t.index "workspace_id, lower(name)", unique: true, where: "removed_at IS NULL",
        name: "index_labels_on_workspace_and_live_name"
      t.check_constraint "char_length(name) BETWEEN 1 AND 32", name: "labels_name_length"
      t.check_constraint "colour IN ('red', 'orange', 'yellow', 'green', 'teal', 'blue', 'purple', 'grey')", name: "labels_colour"
    end
  end

  def create_task_labels
    create_table :task_labels, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true
      t.references :task, type: :uuid, null: false, foreign_key: true, index: false
      t.references :label, type: :uuid, null: false, foreign_key: true

      t.index [ :task_id, :label_id ], unique: true
    end
  end

  def create_views
    create_table :views, id: :uuid do |t|
      t.references :workspace, type: :uuid, null: false, foreign_key: true, index: false
      t.text :name, null: false
      t.integer :position, null: false
      t.jsonb :filters, null: false, default: {}
      t.text :layout, null: false
      t.text :grouping, null: false, default: "none"
      t.text :sorting, null: false
      t.text :default_key

      t.index [ :workspace_id, :position ]
      t.index [ :workspace_id, :default_key ], unique: true, where: "default_key IS NOT NULL",
        name: "index_views_once_per_default"
      t.check_constraint "jsonb_typeof(filters) = 'object'", name: "views_object_filters"
      t.check_constraint "layout IN ('board', 'list')", name: "views_layout"
      t.check_constraint "grouping IN ('none', 'state', 'project', 'agent', 'label', 'priority')", name: "views_grouping"
      t.check_constraint "sorting IN ('priority', 'time_in_state', 'last_change', 'spend')", name: "views_sorting"
      t.check_constraint "default_key IN ('waiting_on_you', 'blocked', 'no_change_for_a_day')", name: "views_default_key"
    end
  end
end
