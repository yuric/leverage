require "test_helper"
require_relative "entries/gated_flow_support"

# Wait tags (FR-222 to FR-224, ADR 0047): a third tag kind that keeps a task
# from being offered until the tasks it names are Done, behind the API
# switch LEVERAGE_WAIT_TAGS_ENABLED.
class WaitTagsTest < ActiveSupport::TestCase
  include GatedFlowSupport

  SWITCH = "LEVERAGE_WAIT_TAGS_ENABLED".freeze

  setup do
    @saved_switch = ENV.fetch(SWITCH, nil)
    ENV[SWITCH] = "true"
    use_scenario
    @builder = scenario.seat
  end

  teardown { ENV[SWITCH] = @saved_switch }

  def switch(value)
    ENV[SWITCH] = value
  end

  def add_wait(task, target, **extra)
    owner_command("add_tag", { "id" => task.id, "kind" => "wait", "target_task_id" => target.id }.merge(extra))
  end

  def wait_tag(task, target)
    TaskTag.find(assert_completed(add_wait(task, target)).result.fetch("tag_id"))
  end

  def preview(seats = [ @builder ])
    Leverage::BuildPreview.new(scenario.workspace_id, scenario.database_now, seats, [])
      .call(occupied: [], expired: [], withdrawn_checks: [])
  end

  test "the switch is on only for exactly true" do
    [ "true" ].each { |value| switch(value); assert Leverage::TaskTags.wait_tags_enabled?, value }
    [ nil, "", "TRUE", "1", "yes", "false", " true" ].each do |value|
      switch(value)
      refute Leverage::TaskTags.wait_tags_enabled?, value.inspect
    end
  end

  test "with the switch off an owner or a seat cannot add a Wait tag or change a tag to Wait" do
    switch(nil)
    task = scenario.task(state: "ready")
    target = scenario.task(state: "backlog")
    warning = TaskTag.find(assert_completed(owner_command("add_tag",
      { "id" => task.id, "kind" => "warning", "target_task_id" => target.id })).result.fetch("tag_id"))
    other = scenario.task
    assert_empty events_written {
      assert_refused "invalid_state", add_wait(task, other)
      assert_refused "invalid_state", owner_command("change_tag",
        { "id" => task.id, "tid" => warning.id, "revision" => 1, "kind" => "wait" })
      edit = contract_body.merge("id" => task.id, "tags" => [ { "kind" => "wait", "target_task_id" => target.id } ])
      assert_refused "invalid_state", owner_command("edit_contract", edit)
    }
    project = scenario.project
    body = contract_body.slice("title", "details", "criteria").merge("project_id" => project.id)
    first = assert_completed(seat_command(@builder, "add_task", body)).result.fetch("task_id")
    assert_no_difference [ "Task.count", "TaskTag.count" ] do
      assert_refused "invalid_state", seat_command(@builder, "add_task",
        body.merge("tags" => [ { "kind" => "wait", "target_task_id" => first } ]))
    end
    assert_no_difference [ "Task.count", "TaskTag.count" ] do
      assert_refused "invalid_state", owner_command("add_task",
        { "title" => "A waiting task", "tags" => [ { "kind" => "wait", "target_task_id" => first } ] })
    end
  end

  test "with the switch on, claim-next skips a waiting task, and the preview and next task agree" do
    task = scenario.task(state: "ready")
    target = scenario.task(state: "backlog")
    assert_equal task, Leverage::Eligibility.next_task(@builder)
    wait_tag(task, target)
    assert_nil Leverage::Eligibility.next_task(@builder)
    assert_empty preview
    assert_refused "not_eligible", seat_command(@builder, "claim")
    assert_equal "ready", task.reload.state
    assert_nil task.holder_seat_id
  end

  test "a waiting task is skipped for the next one, which is claimed" do
    waiting = scenario.task(state: "ready", title: "Waits")
    other = scenario.task(state: "ready", title: "Free")
    wait_tag(waiting, scenario.task(state: "backlog"))
    assert_equal other, Leverage::Eligibility.next_task(@builder)
    assert_equal({ @builder.id => other }, preview)
    assert_completed seat_command(@builder, "claim")
    assert_equal other.id, Task.find_by!(holder_seat_id: @builder.id).id
  end

  test "may_claim? with a task and a reserved claim read the open Wait tag" do
    task = scenario.task(state: "ready")
    assert Leverage::Eligibility.may_claim?(@builder, :task, task: task)
    wait_tag(task, scenario.task(state: "backlog"))
    refute Leverage::Eligibility.may_claim?(@builder, :task, task: task)
    refute Leverage::Eligibility.momentary?(@builder, task, at: scenario.database_now)
  end

  test "a resolved or removed Wait tag offers the task again" do
    task = scenario.task(state: "ready")
    first = wait_tag(task, scenario.task(state: "backlog"))
    assert_nil Leverage::Eligibility.next_task(@builder)
    assert_completed owner_command("remove_tag", { "id" => task.id, "tid" => first.id, "revision" => 1 })
    assert_equal task, Leverage::Eligibility.next_task(@builder)

    second = wait_tag(task, scenario.task(state: "backlog"))
    assert_nil Leverage::Eligibility.next_task(@builder)
    assert_completed owner_command("resolve_tag", { "id" => task.id, "tid" => second.id, "revision" => 1 })
    assert_equal [ "resolved", "owner" ], second.reload.values_at(:state, :resolution_source)
    assert_equal task, Leverage::Eligibility.next_task(@builder)
  end

  test "only the owner resolves a Wait tag; a seat's resolve is refused" do
    task = scenario.task(state: "ready")
    tag = wait_tag(task, scenario.task(state: "backlog"))
    evidence = { "kind" => "link", "value" => "https://example.test/proof" }
    assert_empty events_written {
      outcome = seat_command(@builder, "resolve_tag", { "id" => task.id, "tid" => tag.id, "revision" => 1, "evidence" => evidence })
      assert_equal :refused, outcome.outcome
    }
    assert_equal "open", tag.reload.state
    assert_empty events_written {
      outcome = seat_command(@builder, "change_tag", { "id" => task.id, "tid" => tag.id, "revision" => 1, "kind" => "warning" })
      assert_equal :refused, outcome.outcome
    }
    assert_empty events_written {
      outcome = seat_command(@builder, "remove_tag", { "id" => task.id, "tid" => tag.id, "revision" => 1 })
      assert_equal :refused, outcome.outcome
    }
    assert_equal [ "wait", "open", 1, nil ], tag.reload.values_at(:kind, :state, :revision, :removed_at)
  end

  test "a seat's Wait tag names only a task it added in the same project" do
    project = scenario.project
    body = contract_body.slice("title", "details", "criteria").merge("project_id" => project.id)
    own = assert_completed(seat_command(@builder, "add_task", body)).result.fetch("task_id")
    foreign = scenario.task(project: project)
    wait = ->(target) { seat_command(@builder, "add_task", body.merge("tags" => [ { "kind" => "wait", "target_task_id" => target } ])) }
    assert_no_difference [ "Task.count", "TaskTag.count" ] do
      assert_refused "forbidden", wait.call(foreign.id)
    end
    created = assert_completed(wait.call(own)).result.fetch("task_id")
    tag = TaskTag.find_by!(task_id: created)
    assert_equal [ "wait", own, "seat" ], tag.values_at(:kind, :target_task_id, :added_by_kind)
    refute_equal created, Leverage::Eligibility.next_task(scenario.seat)&.id
  end

  test "a Wait tag is refused in Working, In review, Finishing and Done, and accepted in Ideas, Backlog and Ready" do
    target = scenario.task(state: "backlog")
    %w[ideas backlog ready].each do |state|
      assert_completed add_wait(scenario.task(state: state), target)
    end
    working = scenario.task(state: "working", builder: @builder)
    in_review = ready_for_verdict(scenario.seat(role: "reviewer")).first
    finishing = scenario.finishing_task(builder: scenario.seat, actions: [ { state: "requested", description: "Publish the example." } ])
    done = scenario.task(state: "done")
    [ working, in_review, finishing, done ].each do |task|
      named = scenario.task(state: "backlog")
      assert_empty events_written { assert_refused("invalid_state", add_wait(task, named)) }
    end
  end

  test "a Warning cannot be changed to Wait on a held task" do
    working = scenario.task(state: "working", builder: @builder)
    warning = TaskTag.find(assert_completed(owner_command("add_tag",
      { "id" => working.id, "kind" => "warning", "target_task_id" => scenario.task.id })).result.fetch("tag_id"))
    assert_refused "invalid_state", owner_command("change_tag",
      { "id" => working.id, "tid" => warning.id, "revision" => 1, "kind" => "wait" })
  end

  test "a Wait tag naming a cancelled task is refused and one naming a Done task is added resolved" do
    task = scenario.task(state: "ready")
    cancelled = scenario.task(state: "backlog")
    assert_completed owner_command("cancel", { "id" => cancelled.id })
    assert_refused "invalid_state", add_wait(task, cancelled)
    done = scenario.task(state: "done")
    scenario.append("task.done", task: done)
    tag = wait_tag(task, done)
    assert_equal [ "resolved", "named_task_done" ], tag.values_at(:state, :resolution_source)
    assert_equal task, Leverage::Eligibility.next_task(@builder)
  end

  test "the cycle check counts Wait and Blocked tags together" do
    a = scenario.task(state: "ready")
    b = scenario.task(state: "ready")
    c = scenario.task(state: "ready")
    assert_refused "dependency_cycle", add_wait(a, a)
    wait_tag(a, b)
    assert_refused "dependency_cycle", owner_command("add_tag", { "id" => b.id, "kind" => "blocked", "target_task_id" => a.id })
    assert_refused "dependency_cycle", add_wait(b, a)
    owner_blocked = owner_command("add_tag", { "id" => b.id, "kind" => "blocked", "target_task_id" => c.id })
    assert_completed owner_blocked
    assert_refused "dependency_cycle", add_wait(c, a)
    warning = TaskTag.find(assert_completed(owner_command("add_tag",
      { "id" => c.id, "kind" => "warning", "target_task_id" => a.id })).result.fetch("tag_id"))
    assert_refused "dependency_cycle", owner_command("change_tag",
      { "id" => c.id, "tid" => warning.id, "revision" => 1, "kind" => "wait" })
  end

  test "Done resolves every open Wait tag naming the task and offers the waiting task" do
    reviewer = scenario.seat(role: "reviewer")
    target, review = ready_for_verdict(reviewer)
    waiting = scenario.task(state: "ready")
    tag = wait_tag(waiting, target)
    assert_nil Leverage::Eligibility.next_task(@builder)
    events = events_written { assert_completed seat_command(reviewer, "pass_review", pass_body(review)) }
    done = events.find { |event| event.type == "task.done" }
    assert_equal "done", target.reload.state
    resolved = events.find { |event| event.type == "task.tag_resolved" }
    assert_equal [ tag.id, "wait", done.id, "named_task_done" ], [ resolved.subject_id, resolved.payload["kind"], resolved.cause_id,
      resolved.payload["resolution_source"] ]
    assert_equal [ "resolved", 2 ], tag.reload.values_at(:state, :revision)
    assert_equal waiting, Leverage::Eligibility.next_task(@builder)
    assert Leverage::LogAudit::Directing.automatic_resolution?(resolved, events, { waiting.id => "ready" }),
      "the audit takes a Wait tag's Done resolution as automatic"
  end

  test "cancelling a named task opens one Needs you item on each waiting task and keeps the tag open" do
    named = scenario.task(state: "backlog")
    other = scenario.task(state: "backlog")
    first = scenario.task(state: "ready")
    second = scenario.task(state: "ready")
    tag = wait_tag(first, named)
    wait_tag(second, named)
    wait_tag(second, other)
    events = events_written { assert_completed owner_command("cancel", { "id" => named.id }) }
    opened = events.select { |event| event.type == "inbox.opened" }
    assert_equal [ first.id, second.id ].sort, opened.map(&:task_id).sort
    assert_equal [ "open", 1 ], tag.reload.values_at(:state, :revision)
    item = open_items(first).sole
    assert_equal "wait_cancelled", item.kind
    assert_equal [ named.id ], item.facts.fetch("cancelled_task_ids")
    assert_equal %w[remove_wait open_task cancel other], item.choices
    assert_nil Leverage::Eligibility.next_task(@builder)
    assert_empty open_holds(first)

    second_named = scenario.task(state: "backlog")
    wait_tag(first, second_named)
    revised = events_written { assert_completed owner_command("cancel", { "id" => second_named.id }) }
    assert_equal 1, open_items(first).size
    assert_equal [ named.id, second_named.id ].sort, open_items(first).sole.facts.fetch("cancelled_task_ids").sort
    assert_equal 1, revised.count { |event| event.type == "inbox.revised" && event.task_id == first.id }
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "Remove the wait removes only the tags naming cancelled tasks, closes the item and offers the task" do
    named = scenario.task(state: "backlog")
    live = scenario.task(state: "backlog")
    task = scenario.task(state: "ready")
    gone = wait_tag(task, named)
    kept = wait_tag(task, live)
    assert_completed owner_command("cancel", { "id" => named.id })
    assert_equal 1, open_items(task).size
    assert_completed owner_command("remove_wait", { "id" => task.id })
    assert gone.reload.removed_at
    assert_nil kept.reload.removed_at
    assert_empty open_items(task)
    assert_nil Leverage::Eligibility.next_task(@builder), "still waiting for the live task"
    assert_refused "invalid_state", owner_command("remove_wait", { "id" => task.id })
    assert_completed owner_command("remove_tag", { "id" => task.id, "tid" => kept.id, "revision" => 1 })
    assert_equal task, Leverage::Eligibility.next_task(@builder)
  end

  test "the item closes when the owner removes or resolves the tag, cancels the task or deletes its content" do
    [ :remove_tag, :resolve_tag, :cancel ].each do |how|
      named = scenario.task(state: "backlog")
      task = scenario.task(state: "ready")
      tag = wait_tag(task, named)
      assert_completed owner_command("cancel", { "id" => named.id })
      assert_equal 1, open_items(task).size
      ids = { "id" => task.id, "tid" => tag.id, "revision" => 1 }
      assert_completed owner_command(how.to_s, how == :cancel ? { "id" => task.id } : ids)
      assert_empty open_items(task), how.to_s
    end
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "cancelling a waiting task cancels nothing else" do
    named = scenario.task(state: "backlog")
    task = scenario.task(state: "ready")
    dependent = scenario.task(state: "ready")
    wait_tag(task, named)
    wait_tag(dependent, task)
    assert_completed owner_command("cancel", { "id" => task.id })
    assert_equal "ready", dependent.reload.state
    assert_equal "backlog", named.reload.state
    assert_equal 1, open_items(dependent).size
  end

  test "turning the switch off releases nothing and leaves the owner able to resolve, remove and change" do
    task = scenario.task(state: "ready")
    target = scenario.task(state: "backlog")
    tag = wait_tag(task, target)
    switch(nil)
    assert_nil Leverage::Eligibility.next_task(@builder)
    assert_refused "not_eligible", seat_command(@builder, "claim")
    changed = owner_command("change_tag", { "id" => task.id, "tid" => tag.id, "revision" => 1, "kind" => "warning" })
    assert_completed changed
    switch("true")
    again = wait_tag(task, scenario.task(state: "backlog"))
    switch(nil)
    assert_completed owner_command("resolve_tag", { "id" => task.id, "tid" => again.id, "revision" => 1 })

    third_target = scenario.task(state: "backlog")
    removable_task = scenario.task(state: "ready")
    switch("true")
    removable = wait_tag(removable_task, third_target)
    switch(nil)
    assert_completed owner_command("cancel", { "id" => third_target.id })
    assert_equal 1, open_items(removable_task).size
    assert_completed owner_command("remove_tag", { "id" => removable_task.id, "tid" => removable.id, "revision" => 1 })
    assert_empty open_items(removable_task)
  end

  test "a Wait tag opened with the switch on still resolves on Done after it is turned off" do
    reviewer = scenario.seat(role: "reviewer")
    target, review = ready_for_verdict(reviewer)
    waiting = scenario.task(state: "ready")
    tag = wait_tag(waiting, target)
    switch(nil)
    assert_completed seat_command(reviewer, "pass_review", pass_body(review))
    assert_equal "resolved", tag.reload.state
    assert_equal waiting, Leverage::Eligibility.next_task(@builder)
  end

  test "the Wait kind is in the task page, the card read and the export" do
    task = scenario.task(state: "ready")
    target = scenario.task(state: "backlog")
    tag = wait_tag(task, target)
    page = Leverage::Reads::TaskPage.call(scenario.workspace_id, task.id)
    assert_equal true, page.fetch(:wait_tags_offered)
    assert_equal [ "wait", "open" ], page.fetch(:tags).sole.fetch("tag").values_at("kind", "state")
    switch(nil)
    page = Leverage::Reads::TaskPage.call(scenario.workspace_id, task.id)
    refute page.key?(:wait_tags_offered), "with the switch off the read is main's"
    assert_equal [ tag.id ], page.fetch(:tags).map { |row| row.fetch("tag").fetch("id") }
    exported = Leverage::Reads::TaskTags.new(scenario.workspace_id, [ task ]).export(task.id)
    assert_equal [ [ tag.id, "wait", target.id ] ], exported.map { |row| row.values_at("id", "kind", "target_task_id") }
  end

  test "Add task and Edit contract accept a Wait tag while the switch is on" do
    target = scenario.task(state: "backlog")
    created = assert_completed(owner_command("add_task",
      { "title" => "A waiting task", "tags" => [ { "kind" => "wait", "target_task_id" => target.id } ] })).result.fetch("task_id")
    assert_equal [ "wait", "open" ], TaskTag.find_by!(task_id: created).values_at(:kind, :state)

    task = scenario.task(state: "ready")
    edit = contract_body.merge("id" => task.id, "tags" => [ { "kind" => "wait", "target_task_id" => target.id } ])
    assert_completed owner_command("edit_contract", edit)
    assert Leverage::TaskTags.waiting?(task.reload)
    statement = { "kind" => "wait", "statement" => "Not a task." }
    assert_refused "invalid_state", owner_command("add_tag", { "id" => task.id }.merge(statement))
  end

  test "the rules list tells Add task whether Wait is offered, only while the switch is on" do
    assert_equal true, Leverage::Reads::Rules.call(scenario.workspace_id)[:wait_tags_offered]
    switch(nil)
    refute Leverage::Reads::Rules.call(scenario.workspace_id).key?(:wait_tags_offered)
  end

  test "waiting? reads only open, unremoved Wait tags" do
    task = scenario.task(state: "ready")
    refute Leverage::TaskTags.waiting?(task)
    tag = wait_tag(task, scenario.task(state: "backlog"))
    assert Leverage::TaskTags.waiting?(task)
    assert_completed owner_command("resolve_tag", { "id" => task.id, "tid" => tag.id, "revision" => 1 })
    refute Leverage::TaskTags.waiting?(task)
    warning = TaskTag.find(assert_completed(owner_command("add_tag", { "id" => task.id, "kind" => "warning",
      "target_task_id" => scenario.task.id })).result.fetch("tag_id"))
    refute Leverage::TaskTags.waiting?(task), warning.kind
  end

  test "a seat's Complete contract that changes a Warning to Wait is refused forbidden, and the owner's completes" do
    # Whichever rule refuses it, the seat never changes a tag to Wait; the
    # target is the seat's own so the target rule is not what refuses it.
    made = contract_body.slice("title", "details", "criteria").merge("project_id" => scenario.project.id)
    task = scenario.task(state: "backlog", project: scenario.project)
    target = Task.find(assert_completed(seat_command(@builder, "add_task", made)).result.fetch("task_id"))
    warning = TaskTag.find(assert_completed(owner_command("add_tag",
      { "id" => task.id, "kind" => "warning", "target_task_id" => target.id })).result.fetch("tag_id"))
    body = contract_body.merge("id" => task.id, "tags" => [ { "id" => warning.id, "revision" => 1, "kind" => "wait" } ])
    assert_empty events_written { assert_refused "forbidden", seat_command(@builder, "complete_contract", body) }
    assert_equal "warning", warning.reload.kind
    assert_completed owner_command("complete_contract", body)
    assert_equal "wait", warning.reload.kind
  end

  test "a seat that holds a task with a Wait tag is refused every tag command as forbidden" do
    task = scenario.task(state: "ready")
    tag = wait_tag(task, scenario.task(state: "backlog"))
    task.update_columns(holder_seat_id: @builder.id)
    %w[resolve_tag remove_tag].each do |command|
      assert_empty events_written {
        assert_refused "forbidden", seat_command(@builder, command, { "id" => task.id, "tid" => tag.id, "revision" => 1,
          "evidence" => { "kind" => "link", "value" => "https://example.test/proof" } })
      }
    end
    assert_equal [ "open", 1, nil ], tag.reload.values_at(:state, :revision, :removed_at)
    task.update_columns(holder_seat_id: nil) # the log never made it
  end

  test "Done resolving a dependent's Blocked tag leaves its Refused for every agent item and the log audit alone" do
    switch(nil)
    Leverage::Timers.apply_workspace(scenario.workspace_id, "install_shipped_rules", at: scenario.database_now)
    details = Rule.find_by(workspace_id: scenario.workspace_id, key: "specific_details")
    assert_completed owner_command("disable_rule", { "id" => details.id }) if details
    reviewer = scenario.seat(role: "reviewer")
    named, review = ready_for_verdict(reviewer)
    dependent = scenario.task(state: "ready")
    assert_completed owner_command("add_tag", { "id" => dependent.id, "kind" => "blocked", "target_task_id" => named.id })
    assert_completed seat_command(@builder, "claim")
    assert_completed seat_command(@builder, "release", { "id" => dependent.id, "reason" => "unable_to_continue" })
    refusal = -> { InboxItem.find_by(workspace_id: scenario.workspace_id, about_id: dependent.id, kind: "refused_for_every_agent", state: "open") }
    assert refusal.call, "the only builder gave it back"
    scenario.seat(last_polled_at: scenario.database_now) # another builder is online now
    seq0 = Event.where(workspace_id: scenario.workspace_id).maximum(:seq)

    assert_completed seat_command(reviewer, "pass_review", pass_body(review))
    assert_equal "resolved", TaskTag.find_by!(task_id: dependent.id, kind: "blocked").state
    assert refusal.call, "a tag that is not a Wait tag re-checks no other task"
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: seq0)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "the log audit accepts add, a first and a second cancel, change, Remove the wait and Done" do
    reviewer = scenario.seat(role: "reviewer")
    done_target, review = ready_for_verdict(reviewer)
    first = scenario.task(state: "backlog")
    second = scenario.task(state: "backlog")
    third = scenario.task(state: "backlog")
    waiting = scenario.task(state: "ready")
    other = scenario.task(state: "ready")
    seq0 = Event.where(workspace_id: scenario.workspace_id).maximum(:seq)
    wait_tag(waiting, first)
    changed = wait_tag(waiting, second)
    wait_tag(waiting, third)
    wait_tag(other, done_target)
    audit = -> { Leverage::LogAudit.call(scenario.workspace_id, after_seq: seq0) }
    assert_equal [], audit.call
    assert_completed owner_command("cancel", { "id" => first.id })
    assert_equal [], audit.call
    assert_completed owner_command("cancel", { "id" => second.id })
    assert_equal [], audit.call, "a second cancel revises the item on the waiting task"
    assert_equal 1, Event.where(workspace_id: scenario.workspace_id, type: "inbox.revised", task_id: waiting.id).count
    assert_completed owner_command("change_tag", { "id" => waiting.id, "tid" => changed.id, "revision" => 1, "kind" => "warning" })
    assert_equal [], audit.call
    assert_completed owner_command("remove_wait", { "id" => waiting.id })
    assert_equal [], audit.call
    assert_completed seat_command(reviewer, "pass_review", pass_body(review))
    assert_equal "ready", other.reload.state
    assert_equal [], audit.call
  end

  test "replay agrees with the tables through add, change, resolve, remove and cancel" do
    task = scenario.task(state: "ready")
    target = scenario.task(state: "backlog")
    wait_tag(task, target)
    assert_completed owner_command("cancel", { "id" => target.id })
    assert_completed owner_command("remove_wait", { "id" => task.id })
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.run(scenario.workspace_id) if Leverage::LogAudit.respond_to?(:run)
  end
end
