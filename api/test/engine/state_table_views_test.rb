require "test_helper"
require_relative "entries/gated_flow_support"

class StateTableViewsTest < ActiveSupport::TestCase
  include GatedFlowSupport

  COMMANDS = %w[create_label change_label remove_label set_task_labels save_view remove_view install_default_views].freeze

  StateTableCases.define(self, COMMANDS) do |kase|
    use_scenario
    command = kase.command
    expected = kase.events
    params = case command
    when "create_label" then { "name" => "Example label", "colour" => "red" }
    when "change_label" then { "id" => label.id, "name" => "Renamed label", "colour" => "blue" }
    when "remove_label" then { "id" => label.id }
    when "set_task_labels" then { "id" => task_in(kase.from).id, "label_ids" => [ label.id ] }
    when "save_view" then { "name" => "Example view", "position" => 0, "filters" => {}, "layout" => "list", "grouping" => "none", "sorting" => "priority" }
    when "remove_view" then { "id" => view.id }
    when "install_default_views"
      expected = %w[view.saved view.saved view.saved]
      {}
    end
    written = events_written do
      result = command == "install_default_views" ? timer(command) : owner_command(command, params)
      assert_completed result
    end
    assert_equal expected, types(written), kase.name
    assert_equal kase.to, Task.find(params.fetch("id")).state if kase.to
  end

  test "an upgrade installs three defaults once and preserves a rename, removal and a saved filter" do
    use_scenario
    start = scenario.workspace.last_seq
    assert_completed timer("install_default_views")
    original = SavedView.where(workspace_id: scenario.workspace_id).order(:position).to_a
    assert_equal [ "Waiting on you", "Blocked", "No change for a day" ], original.map(&:name)
    assert_equal [ "waiting_on_you", "blocked", "no_change_for_a_day" ], original.map(&:default_key)
    assert_equal [ "priority", "priority", "time_in_state" ], original.map(&:sorting)
    assert_equal [ [ "list", "none" ] ] * 3, original.map { |view| view.values_at(:layout, :grouping) }
    assert_equal({ "waiting_on_you" => true }, original.first.filters)
    assert_equal({ "has_open_blocked_tag" => true }, original.second.filters)
    assert_equal 24, original.last.filters.fetch("minimum_hours_in_state")
    assert_equal Leverage::Contract.list("task_states") - %w[done cancelled], original.last.filters.fetch("states")
    seeded = scenario.workspace.reload.default_views_seeded_at
    assert seeded
    assert_completed owner_command("remove_view", { "id" => original.second.id })
    args = original.first.attributes.slice("id", "position", "filters", "layout", "grouping", "sorting").merge("name" => "Revised")
    assert_completed owner_command("save_view", args)
    Rails.application.load_tasks unless Rake::Task.task_defined?("leverage:install_default_views")
    install = Rake::Task["leverage:install_default_views"]
    assert_empty events_written { install.invoke }
    assert_includes Rails.root.join("bin/docker-entrypoint").read, "./bin/rails leverage:install_default_views"
    assert_equal seeded, scenario.workspace.reload.default_views_seeded_at
    assert_equal [ "Revised", "No change for a day" ], SavedView.where(workspace_id: scenario.workspace_id).order(:position).pluck(:name)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: start)
  ensure
    install&.reenable
  end

  private

  def label = Label.create!(workspace_id: scenario.workspace_id, name: "Example label", colour: "red")
  def view = SavedView.create!(workspace_id: scenario.workspace_id, name: "Example view", position: 0, layout: "list", sorting: "priority")
  def task_in(state) = state == "finishing" ? scenario.finishing_task(actions: [ { state: "approved" } ]) : scenario.task(state: state)
end
