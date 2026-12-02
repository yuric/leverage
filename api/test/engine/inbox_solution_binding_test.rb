require "test_helper"
require_relative "entries/jobs_support"

class InboxSolutionBindingTest < ActiveSupport::TestCase
  include JobsSupport

  setup do
    use_scenario
    @task = scenario.task(state: "working", builder: own_seat)
    @hold = scenario.hold(@task, reason: "budget")
    @item = InboxItem.find_by!(hold_id: @hold.id)
  end

  test "an open item binds its task, operation, revision and displayed values before running anything" do
    another = scenario.task(state: "working", builder: own_seat)
    invalid = [
      [ "cancel", { "id" => another.id, "binding" => binding("cancel") } ],
      [ "cancel", { "id" => @task.id, "binding" => binding("other") } ],
      [ "cancel", { "id" => @task.id, "binding" => binding("cancel").merge("revision" => 2) } ],
      [ "cancel", { "id" => @task.id, "binding" => binding("cancel").merge("shown_values" => { "text" => "Stale" }) } ]
    ]
    assert_empty events_written {
      invalid.each { |command, params| assert_refused("invalid_state", owner_command(command, params)) }
    }
    assert_equal %w[working working], [ @task.reload.state, another.reload.state ]
    assert_equal "open", @item.reload.state
  end

  test "a bound Other creates one quoted task comment, revises only its item and never settles it" do
    params = { "id" => @task.id, "text" => "Use the sample account.", "binding" => binding("other", shown: { "text" => "Use the sample account." }) }
    key = SecureRandom.uuid
    events = events_written { assert_completed(owner_command("add_comment", params, key: key)) }
    assert_equal %w[comment.added inbox.revised], types(events).select { |type| %w[comment.added inbox.revised].include?(type) }
    assert_equal events.first.id, events.find { |e| e.type == "inbox.revised" }.cause_id
    assert_equal 2, @item.reload.revision
    assert_equal "open", @item.state
    assert_nil @hold.reload.closed_at
    assert_equal [ "Use the sample account." ], Comment.where(task_id: @task.id).pluck(:text)
    assert_empty events_written {
      assert_completed(owner_command("add_comment", params, key: key))
      assert_refused("invalid_state", owner_command("add_comment", params))
    }
  end

  test "Other requires the owner's displayed text and refuses changes to the submitted text" do
    params = { "id" => @task.id, "text" => "Typed last." }
    assert_empty events_written {
      [ {}, { "text" => "Displayed first." } ].each do |shown|
        assert_refused("invalid_state", owner_command("add_comment", params.merge("binding" => binding("other", shown: shown))))
      end
    }
    assert_empty Comment.where(task_id: @task.id)
  end

  test "a stopped action's bound choice cannot waive a different action on the same task" do
    task = scenario.finishing_task(actions: [ { state: "stopped", description: "First." }, { state: "stopped", description: "Second." } ])
    first, second = Action.where(task_id: task.id).order(:position).to_a
    hold = scenario.hold(task, reason: "action_stopped", facts: { action_id: first.id, any_action_started: false, rule_check_id: nil })
    item = InboxItem.find_by!(hold_id: hold.id)
    assert_empty events_written {
      assert_refused("invalid_state", owner_command("waive_action", { "id" => second.id, "binding" => binding("waive", item) }))
    }
    assert_equal %w[stopped stopped], [ first.reload.state, second.reload.state ]
  end

  test "a recommended amount is bound to the displayed value while the owner can edit the actual cap" do
    @task.update!(budget_cap: 10, spent: 20)
    @item.update!(recommended_choice: "raise_cap", suggested_value: { "budget_cap" => 12 }, recommendation_reason: "Allow the next check.")
    params = { "id" => @task.id, "budget_cap" => 15 }
    assert_empty events_written {
      assert_refused("invalid_state", owner_command("change_task_cap", params.merge("binding" => binding("raise_cap", shown: { "budget_cap" => 15 }))))
    }
    assert_completed(owner_command("change_task_cap", params.merge("binding" => binding("raise_cap", shown: { "budget_cap" => 12 }))))
    assert_equal 15, @task.reload.budget_cap
  end

  test "a historical open item offers Other last and navigation validates the exact screen and revision" do
    @item.update!(choices: %w[raise_cap cancel])
    options = Leverage::InboxSolutions.options(@item)
    assert_equal %w[raise_cap cancel other], options.pluck(:choice)
    assert_equal "Other", options.last.fetch(:text)
    assert_equal({}, options.last.fetch(:shown_values))
    agent = own_seat
    workspace = scenario.workspace_id
    navigation = InboxItem.create!(workspace_id: workspace, about_kind: "seat", about_id: agent.id,
      kind: "agent_restart_failed", choices: %w[start open_agents], facts: {}, opened_at: scenario.database_now)
    assert_equal({ screen: "agents" }, Leverage::InboxSolutions.navigation(workspace, navigation.id, 1, "open_agents"))
    assert_nil Leverage::InboxSolutions.navigation(workspace, navigation.id, 1, "open_task")
    assert_nil Leverage::InboxSolutions.navigation(workspace, navigation.id, 2, "open_agents")
  end

  test "a non-task Other note belongs only to its bound item and is stored outside the event" do
    agent = own_seat
    item = InboxItem.create!(workspace_id: scenario.workspace_id, about_kind: "seat", about_id: agent.id,
      kind: "agent_restart_failed", choices: %w[start open_agents], facts: {}, opened_at: scenario.database_now)
    params = { "id" => item.id, "text" => "Contact the project owner.", "binding" => binding("other", item, shown: { "text" => "Contact the project owner." }) }
    assert_refused("invalid_state", owner_command("add_inbox_note", params.merge("id" => @item.id)))
    before = Comment.count
    key = SecureRandom.uuid
    events = events_written { assert_completed(owner_command("add_inbox_note", params, key: key)) }
    assert_equal %w[inbox.note_added inbox.revised], types(events)
    note = InboxNote.where(inbox_item_id: item.id).sole
    assert_equal "Contact the project owner.", note.text
    assert_equal note.created_at, events.first.at
    assert_equal({ "note_id" => note.id }, events.first.payload)
    assert_equal item.id, events.first.subject_id
    assert_equal 2, item.reload.revision
    assert_equal "open", item.state
    assert_equal before, Comment.count
    assert_empty events_written { assert_completed(owner_command("add_inbox_note", params, key: key)) }
  end

  test "a cap change only revises a still-open item when the displayed amount changes" do
    @task.update!(budget_cap: 10, spent: 20)
    other = scenario.task(state: "working", builder: own_seat)
    other_item = InboxItem.find_by!(hold_id: scenario.hold(other, reason: "budget").id)
    events = events_written { assert_completed(owner_command("change_task_cap", { "id" => @task.id, "budget_cap" => 12 })) }
    revised = events.select { |e| e.type == "inbox.revised" }
    assert_equal [ @item.id ], revised.map(&:subject_id)
    assert_equal events.find { |e| e.type == "task.changed" }.id, revised.sole.cause_id
    assert_equal 2, @item.reload.revision
    assert_equal 1, other_item.reload.revision
    assert_equal "open", @item.state
    same = events_written { assert_completed(owner_command("change_task_cap", { "id" => @task.id, "budget_cap" => 12 })) }
    assert_empty same.select { |event| event.type == "inbox.revised" }
  end

  private

  def binding(choice, item = @item, shown: {})
    { "item_id" => item.id, "revision" => 1, "choice" => choice, "shown_values" => shown }
  end
end
