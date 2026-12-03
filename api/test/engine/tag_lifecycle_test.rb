require "test_helper"
require_relative "entries/gated_flow_support"

class TagLifecycleTest < ActiveSupport::TestCase
  include GatedFlowSupport

  setup do
    use_scenario
    @builder = scenario.seat
  end

  def add(task, **definition)
    answer = owner_command("add_tag", { "id" => task.id, "kind" => "blocked" }.merge(definition.stringify_keys))
    TaskTag.find(assert_completed(answer).result.fetch("tag_id"))
  end

  test "Pass on a started criterion requires the changed briefing before it refuses an open Blocked tag" do
    task = scenario.task(state: "working", builder: @builder)
    criterion = Criterion.find_by!(task_id: task.id, kind: "build")
    ids = { "id" => task.id, "cid" => criterion.id }
    acknowledge(@builder, task)
    assert_completed seat_command(@builder, "start_criterion", ids)
    add(task, statement: "Wait for the signed example.")
    pass = -> { seat_command(@builder, "pass_criterion", ids.merge("evidence" => { "kind" => "link", "value" => "https://example.test/proof" })) }

    assert_empty events_written { assert_refused "briefing_changed", pass.call }
    acknowledge(@builder, task)
    assert_empty events_written { assert_refused "unblock_first", pass.call }
    assert_equal "started", criterion.reload.state
    assert_empty Evidence.where(criterion_id: criterion.id)
  end

  test "a tag landing while Submit waits withdraws each check and its job and settles the original key" do
    2.times { |n| model_rule(hook: "task.before_submit", name: "Submit check #{n}") }
    online_orchestrator
    task = ready_to_submit(@builder)
    key = new_key
    assert_equal :pending, seat_command(@builder, "submit", submit_body(task), key: key).outcome
    checks = RuleCheck.where(pending_transition_id: Leverage::PendingTransitions.of(task).id).to_a
    assert_equal 2, checks.size
    jobs = checks.map { |check| job_of(check) }
    add(task, statement: "Waiting for the signed example.")
    assert_equal [ "working", @builder.id ], task.reload.values_at(:state, :holder_seat_id)
    assert checks.all? { |check| check.reload.result == "withdrawn" }
    assert jobs.all? { |job| job.reload.state == "withdrawn" }
    assert_empty events_written { assert_refused("unblock_first", seat_command(@builder, "submit", submit_body(task), key: key)) }
  end

  test "a Submit which completed first refuses a Blocked tag and an upgrade to Blocked, also in Finishing" do
    working = ready_to_submit(@builder)
    assert_completed seat_command(@builder, "submit", submit_body(working))
    [ working.reload, scenario.finishing_task(builder: @builder, actions: [ { state: "requested", description: "Publish the example." } ]) ].each do |task|
      warning = add(task, kind: "warning", statement: "Check the sample.")
      assert_empty events_written {
        assert_refused "invalid_state", owner_command("add_tag", { "id" => task.id, "kind" => "blocked", "statement" => "Sample." })
        assert_refused "invalid_state", owner_command("change_tag", { "id" => task.id, "tid" => warning.id, "revision" => 1, "kind" => "blocked" })
      }
    end
  end

  %w[pass_review report_action_done waive_action].each do |command|
    test "#{command} resolves every live source with its Done event and skips Cancelled sources" do
      if command == "pass_review"
        caller = scenario.seat(role: "reviewer")
        target, review = ready_for_verdict(caller)
        params = pass_body(review)
      else
        state = command == "waive_action" ? "stopped" : "approved"
        target = scenario.finishing_task(builder: @builder, actions: [ { state: state, description: "Publish the example." } ])
        action = Action.find_by!(task_id: target.id)
        if command == "waive_action"
          scenario.hold(target, reason: "action_stopped", facts: { action_id: action.id, any_action_started: false, rule_check_id: nil })
          params = { "id" => action.id }
        else
          caller = @builder
          acknowledge(caller, target)
          params = { "id" => target.id, "aid" => action.id }
        end
      end
      rows = Array.new(3) { add(scenario.task, target_task_id: target.id) }
      assert_completed owner_command("cancel", { "id" => rows.last.task_id })
      events = events_written do
        assert_completed(caller ? seat_command(caller, command, params) : owner_command(command, params))
      end
      done = events.find { |event| event.type == "task.done" }
      assert_equal "done", target.reload.state
      resolved = events.select { |event| event.type == "task.tag_resolved" }
      assert_equal rows.first(2).map(&:id).sort, resolved.map(&:subject_id).sort
      assert resolved.all? { |event| event.cause_id == done.id && event.payload["resolution_source"] == "named_task_done" }
      assert rows.first(2).all? { |row| row.reload.values_at(:resolution_event_id, :revision, :state) == [ done.id, 2, "resolved" ] }
      assert_equal [ "open", 1 ], rows.last.reload.values_at(:state, :revision)
    end
  end

  test "claim and the read-only preview exclude each blocked release until the complete set is offered again" do
    task = scenario.task(state: "working", builder: @builder)
    add(task, statement: "The sample is missing.")
    second = scenario.seat
    third = scenario.seat
    [ @builder, second ].each_with_index do |seat, i|
      assert_completed seat_command(seat, "claim") if i.positive?
      assert_completed seat_command(seat, "release", { "id" => task.id, "reason" => "blocked" })
    end
    seats = [ @builder, second, third ]
    preview = -> { Leverage::BuildPreview.new(scenario.workspace_id, scenario.database_now, seats, [])
      .call(occupied: [], expired: [], withdrawn_checks: []) }
    page = -> { Leverage::Reads::TaskPage.call(scenario.workspace_id, task.id) }
    assert_equal [ @builder.id, second.id ].sort, page.call.fetch(:blocked_release_seat_ids)
    assert_equal({ third.id => task }, preview.call)
    assert_equal [ nil, nil, task ], seats.map { |seat| Leverage::Eligibility.next_task(seat) }
    [ [], [ second.id ], seats.map(&:id) ].each do |ids|
      assert_refused "invalid_state", owner_command("offer_blocked_task_again", { "id" => task.id, "seat_ids" => ids })
    end
    assert_completed owner_command("offer_blocked_task_again", { "id" => task.id, "seat_ids" => [ second.id, @builder.id ] })
    assert_empty page.call.fetch(:blocked_release_seat_ids)
    assert_equal seats.map(&:id).sort, preview.call.keys.sort
    assert_equal [ task, task, task ], seats.map { |seat| Leverage::Eligibility.next_task(seat) }
  end

  test "a Warning tag refuses nothing: claim, Start and Pass criterion and Submit all complete" do
    ready = scenario.task(state: "ready")
    add(ready, kind: "warning", statement: "The sample may be late.")
    assert_equal ready, Leverage::Eligibility.next_task(@builder)
    assert_completed seat_command(@builder, "claim")
    acknowledge(@builder, ready)
    criterion = Criterion.where(task_id: ready.id, kind: "build").first!
    ids = { "id" => ready.id, "cid" => criterion.id }
    assert_completed seat_command(@builder, "start_criterion", ids)
    assert_completed seat_command(@builder, "pass_criterion", ids.merge("evidence" => { "kind" => "link", "value" => "https://example.test/proof" }))

    builder = scenario.seat
    working = ready_to_submit(builder)
    add(working, kind: "warning", statement: "Check the sample.")
    acknowledge(builder, working)
    assert_completed seat_command(builder, "submit", submit_body(working))
    assert_equal "in_review", working.reload.state
  end

  test "only the creator's own task in the same named project may be a target" do
    project = scenario.project
    other = scenario.project
    body = contract_body.slice("title", "details", "criteria")
    target = assert_completed(seat_command(@builder, "add_task", body.merge("project_id" => project.id))).result.fetch("task_id")
    create = ->(seat, project_id) { seat_command(seat, "add_task", body.merge("project_id" => project_id,
      "tags" => [ { "kind" => "warning", "target_task_id" => target } ])) }
    assert_completed create.call(@builder, project.id)
    another = scenario.seat
    assert_no_difference [ "Task.count", "TaskTag.count" ] do
      assert_refused "forbidden", create.call(another, project.id)
      assert_refused "forbidden", create.call(@builder, other.id)
      assert_refused "forbidden", create.call(@builder, nil)
    end
  end

  test "case-insensitive UUIDs retain the named task and tag identity on contract edits" do
    task = scenario.task
    target = scenario.task
    kept = add(task, target_task_id: target.id.upcase)
    removed = add(task, statement: "A superseded obstacle.")
    tags = [ { "id" => kept.id.upcase, "revision" => 1, "kind" => "warning" }, { "kind" => "blocked", "statement" => "New obstacle." } ]
    edit = contract_body.merge("id" => task.id, "tags" => tags)
    assert_completed owner_command("edit_contract", edit)
    assert_equal [ target.id, "warning", 2 ], kept.reload.values_at(:target_task_id, :kind, :revision)
    assert removed.reload.removed_at
    assert_empty events_written { assert_refused "invalid_state", owner_command("edit_contract", edit) }
    assert_equal 2, Leverage::TaskTags.current(task).count
  end
end
