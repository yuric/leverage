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
    @item.update!(recommended_choice: "raise_cap", suggested_value: { "budget_cap" => 24 }, recommendation_reason: "Allow the next check.")
    params = { "id" => @task.id, "budget_cap" => 21 }
    assert_empty events_written {
      stale = owner_command("change_task_cap", params.merge("binding" => binding("raise_cap", shown: { "budget_cap" => 15 })))
      assert_refused "invalid_state", stale
      assert_nil stale.refusal.reason
    }
    assert_completed(owner_command("change_task_cap", params.merge("binding" => binding("raise_cap", shown: { "budget_cap" => 24 }))))
    assert_equal 21, @task.reload.budget_cap
  end

  [ false, true ].each do |recommended|
    test "a raise cap pick requires a supported increase above both limits, recommended #{recommended}" do
      @task.update!(budget_cap: 10, spent: 20)
      @item.update!(recommended_choice: "raise_cap", recommendation_reason: "Allow more work.") if recommended
      shown = Leverage::InboxSolutions.options(@item).find { |option| option.fetch(:choice) == "raise_cap" }
      assert_equal recommended, shown.fetch(:recommended)
      assert_empty shown.fetch(:shown_values)
      assert_empty events_written {
        [ nil, 9, 10, 15, 20, 20.0000001 ].each do |amount|
          refused = owner_command("change_task_cap", { "id" => @task.id, "budget_cap" => amount, "binding" => binding("raise_cap") })
          assert_refused "invalid_state", refused
          assert_equal "Enter a cap above both the current cap and the reported spend, with up to six decimal places.", refused.refusal.reason
        end
      }
      assert_equal 10, @task.reload.budget_cap
      assert_completed owner_command("change_task_cap",
        { "id" => @task.id, "budget_cap" => 20.000001, "binding" => binding("raise_cap") })
      assert_equal BigDecimal("20.000001"), @task.reload.budget_cap
    end
  end

  test "the bound amount must also exceed a current cap higher than the spend" do
    @task.update!(budget_cap: 20, spent: 10)
    refused = owner_command("change_task_cap", { "id" => @task.id, "budget_cap" => 15, "binding" => binding("raise_cap") })
    assert_refused "invalid_state", refused
    assert refused.refusal.reason.present?
    assert_equal 20, @task.reload.budget_cap
  end

  test "a pick cannot add a value absent from the shown option" do
    task = scenario.finishing_task(actions: [ { state: "stopped", description: "First." } ])
    action = Action.find_by!(task_id: task.id)
    hold = scenario.hold(task, reason: "action_stopped", facts: { action_id: action.id, any_action_started: false, rule_check_id: nil })
    item = InboxItem.find_by!(hold_id: hold.id)
    criterion_id = Criterion.where(task_id: task.id, kind: "build").sole.id
    ids = { "criterion_ids" => [ criterion_id ] }

    shown = Leverage::InboxSolutions.options(item).find { |option| option.fetch(:choice) == "return_for_rework" }
    assert_empty shown.fetch(:shown_values)
    assert_empty events_written {
      assert_refused("invalid_state", owner_command("return_for_rework",
        { "id" => task.id, "binding" => binding("return_for_rework", item, shown: ids), **ids }))
    }
    assert_completed owner_command("return_for_rework",
      { "id" => task.id, "binding" => binding("return_for_rework", item), **ids })
  end

  test "a previously displayed cap recommendation cannot clear the limit or reuse a value overtaken by spend" do
    @task.update!(budget_cap: 10, spent: 20)
    [ nil, 15 ].each do |amount|
      shown = { "budget_cap" => amount }
      @item.update!(recommended_choice: "raise_cap", suggested_value: shown, recommendation_reason: "Allow more work.")
      assert_empty events_written {
        assert_refused("invalid_state", owner_command("change_task_cap",
          shown.merge("id" => @task.id, "binding" => binding("raise_cap", shown: shown))))
      }
      assert_equal 10, @task.reload.budget_cap
    end
    # The owner may still enter a new limit in the current, unfilled editor.
    assert_completed(owner_command("change_task_cap", { "id" => @task.id, "budget_cap" => 25, "binding" => binding("raise_cap") }))
    assert_equal 25, @task.reload.budget_cap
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
    assert_equal({ screen: "task", task_id: @task.id }, Leverage::InboxSolutions.navigation(workspace, @item.id, 1, "open_task"))
    assert_nil Leverage::InboxSolutions.navigation(workspace, @item.id, 2, "open_task")
    assert_completed owner_command("cancel", { "id" => @task.id })
    assert_nil Leverage::InboxSolutions.navigation(workspace, @item.id, 1, "open_task")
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

  test "deleting a paused project's content prevents an old budget note draft from reintroducing its text" do
    scenario.with_shipped_rules
    project = scenario.project(budget: 1)
    agent = own_seat
    task = scenario.task(state: "working", project: project, builder: agent)
    assert_completed(seat_command(agent, "report_cost", { "id" => task.id, "tokens" => 40, "spend" => 2 }))
    item = InboxItem.find_by!(workspace_id: scenario.workspace_id, about_id: project.id, kind: "project_budget_reached")
    text = "Keep this project note private."
    params = { "id" => item.id, "text" => text, "binding" => binding("other", item, shown: { "text" => text }) }
    added = events_written { assert_completed(owner_command("add_inbox_note", params)) }.first
    note = InboxNote.find_by!(inbox_item_id: item.id)
    stored_time = note.created_at
    pending = params.merge("binding" => params.fetch("binding").merge("revision" => item.reload.revision))

    assert_completed(owner_command("cancel", { "id" => task.id }))
    assert_empty Job.where(workspace_id: scenario.workspace_id, target_id: item.id)
    # A retained job naming this item must finish even though this kind cannot enqueue one.
    retained = scenario.job(kind: "propose_solutions", task: task, target: item, input: { "revision" => item.revision })
    deleted = events_written { assert_completed(owner_command("delete_content", { "project_id" => project.id })) }
    assert_equal %w[inbox.resolved job.withdrawn content.deleted content.deleted], types(deleted)
    resolved, withdrawn, project_erasure, task_erasure = deleted
    assert_equal [ item.id, project.id, "owner", scenario.owner.id, { "choice" => nil } ],
      [ resolved.subject_id, resolved.project_id, resolved.actor_kind, resolved.actor_id, resolved.payload ]
    assert_equal [ retained.id, resolved.id, "withdrawn" ], [ withdrawn.subject_id, withdrawn.cause_id, retained.reload.state ]
    assert_equal [ project.id, nil, task.id ], [ project_erasure.project_id, project_erasure.task_id, task_erasure.task_id ]
    assert_equal [ "resolved", resolved.at ], [ item.reload.state, item.resolved_at ]
    assert_empty events_written {
      assert_refused("invalid_state", owner_command("add_inbox_note", pending))
      fresh = pending.merge("text" => "New draft.", "binding" => binding("other", item, shown: { "text" => "New draft." }).merge("revision" => item.revision))
      assert_refused("invalid_state", owner_command("add_inbox_note", fresh))
    }
    assert_equal [ [ note.id, stored_time, nil ] ], InboxNote.where(inbox_item_id: item.id).pluck(:id, :created_at, :text)
    tail = Leverage::Reads::EventsTail.call(scenario.workspace_id, after_seq: added.seq - 1, limit: 1)
    assert_equal [ { id: note.id, inbox_item_id: item.id, text: nil, created_at: Leverage::Reads::Shapes.time(stored_time) } ], tail.fetch(:notes)
    refute_includes Leverage::Reads::Inbox.call(scenario.workspace_id).fetch(:items).pluck(:id), item.id
  end

  test "an open budget item retained from before the upgrade refuses notes on an already erased project" do
    project = scenario.project
    project.update!(name: nil, goal: nil, content_deleted_at: scenario.database_now)
    item = InboxItem.create!(workspace_id: scenario.workspace_id, about_kind: "project", about_id: project.id,
      kind: "project_budget_reached", choices: %w[change_budget resume_project], facts: {}, opened_at: scenario.database_now)
    assert_empty Leverage::InboxSolutions.options(item)
    text = "A fresh draft for erased content."
    params = { "id" => item.id, "text" => text, "binding" => binding("other", item, shown: { "text" => text }) }
    assert_empty events_written { assert_refused("invalid_state", owner_command("add_inbox_note", params)) }
    assert_empty InboxNote.where(inbox_item_id: item.id)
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
