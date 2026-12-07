require "test_helper"
require_relative "entries/rule_support"

class TaskClaimLeaseRulesTest < ActiveSupport::TestCase
  include RuleSupport

  setup do
    use_scenario(lease_length_seconds: 600)
    @builder = scenario.seat
  end

  test "startup adds missing shipped lease rules to an existing workspace once" do
    current = scenario.rule(key: "acceptance_criteria", origin: "shipped", enabled: false)
    before = scenario.workspace.reload.last_seq

    install
    defaults = Rule.where(workspace_id: scenario.workspace_id).pluck(:key, :enabled).to_h
    assert_equal [ true, true, false, false ],
      defaults.values_at("give_back_exclusion", "comment_renews_claim", "reclaim_wait", "claim_lease_length")
    refute current.reload.enabled
    assert_equal 1, current.current_version
    assert_equal 10, Event.where(workspace_id: scenario.workspace_id, type: "rule.created").where("seq > ?", before).count

    last = scenario.workspace.reload.last_seq
    install
    assert_equal last, scenario.workspace.reload.last_seq
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  test "each builder that gives work back waits for owner action and the item follows availability" do
    install
    rule = Rule.find_by(workspace_id: scenario.workspace_id, key: "specific_details")
    assert_completed owner_command("disable_rule", { "id" => rule.id }) if rule
    second = scenario.seat(last_polled_at: scenario.database_now)
    task = scenario.task(state: "ready")
    before = scenario.workspace.reload.last_seq

    assert_completed worker(@builder, "claim")
    assert_completed release(@builder, task)
    assert_nil Leverage::Eligibility.next_task(@builder)
    assert_refused "not_eligible", worker(@builder, "claim")
    assert_nil open_refusal(task)

    assert_completed worker(second, "claim")
    assert_completed release(second, task)
    refused_item = open_refusal(task)
    assert refused_item
    assert_equal "open", Leverage::Replay.project(scenario.workspace_id).fetch(:inbox_items).fetch(refused_item.id).fetch("state")
    assert_refused "not_eligible", worker(second, "claim")
    assert_equal 2, RuleCheck.where(task_id: task.id, result: "failed").count

    params = { "id" => task.id, "title" => task.title, "details" => "Edited details.",
               "criteria" => [ { "kind" => "build", "text" => "Run the check." },
                               { "kind" => "review", "text" => "Review the change." } ], "actions" => [] }
    assert_completed owner_command("edit_contract", params)
    assert_nil open_refusal(task)
    assert_equal "resolved", Leverage::Replay.project(scenario.workspace_id).fetch(:inbox_items).fetch(refused_item.id).fetch("state")
    assert_completed owner_command("complete_contract", params)
    assert_completed worker(@builder, "claim")
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  test "a Wait tag closes the Refused for every agent item and removing the last one opens it again" do
    saved = ENV.fetch("LEVERAGE_WAIT_TAGS_ENABLED", nil)
    ENV["LEVERAGE_WAIT_TAGS_ENABLED"] = "true"
    install
    task = scenario.task(state: "ready")
    assert_completed worker(@builder, "claim")
    assert_completed release(@builder, task)
    assert open_refusal(task)

    tags = 2.times.map do
      target = scenario.task(state: "backlog")
      TaskTag.find(assert_completed(owner_command("add_tag", { "id" => task.id, "kind" => "wait", "target_task_id" => target.id })).result.fetch("tag_id"))
    end
    assert_nil open_refusal(task), "a waiting task is refused for no one"
    assert_completed owner_command("remove_tag", { "id" => task.id, "tid" => tags.first.id, "revision" => 1 })
    assert_nil open_refusal(task)
    assert_completed owner_command("remove_tag", { "id" => task.id, "tid" => tags.last.id, "revision" => 1 })
    assert open_refusal(task), "the last Wait tag removed re-checks the task"
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  ensure
    ENV["LEVERAGE_WAIT_TAGS_ENABLED"] = saved
  end

  test "a give-back exclusion offers and recommends only choices that can run without a failed check" do
    install
    task = scenario.task(state: "ready")
    assert_completed worker(@builder, "claim")
    assert_completed release(@builder, task)
    item = open_refusal(task)
    assert_nil item.facts.fetch("rule_check_id")

    choices = %w[edit_contract turn_rule_off cancel other]
    assert_equal choices, item.choices
    shape = Leverage::Reads::Inbox.call(task.workspace_id).fetch(:items).find { |row| row[:id] == item.id }
    assert_equal choices, shape.fetch(:solutions).pluck(:choice)
    job = Job.find_by!(workspace_id: task.workspace_id, target_id: item.id, kind: "propose_solutions")
    assert_equal choices - [ "other" ], job.input.dig("material", "choices").pluck("choice")
    orchestrator = scenario.seat(role: "orchestrator")
    assert_completed worker(orchestrator, "declare_capabilities", "capabilities" => [ "propose_solutions" ])
    claim = worker(orchestrator, "claim_job")
    assert_completed claim
    assert_equal job.id, claim.result.fetch("job_id")
    result = { "recommended_choice" => "override_once", "reason" => "There is no check to override." }
    assert_refused "invalid_state", worker(orchestrator, "submit_job_result", "id" => job.id, "result" => result, "tokens" => 0, "spend" => 0)
    assert_nil item.reload.recommended_choice
  end

  test "a connected builder refused by another claim gate does not suppress Needs you" do
    install
    other = scenario.seat(last_polled_at: scenario.database_now)
    task = scenario.task(state: "ready")
    assert_completed worker(@builder, "claim")
    gate = scenario.rule(hook: "task.before_claim")
    scenario.rule_check(task, rule: gate, result: "failed", subject: other,
      input_hash: Leverage::Rules::ClaimGate.hash_for(task, other.id))

    assert_completed release(@builder, task)
    assert_refused "not_eligible", worker(other, "claim")
    assert open_refusal(task)
  end

  # Seed 420867608: an owner's Change that set every field to what it was
  # opened Refused for every agent on a Ready task, an event the change_seat
  # row has only beside seat.changed, so the audit refused it. A Change that
  # changes nothing writes no event; a real change still re-evaluates.
  test "a Change that changes nothing opens no Refused for every agent item" do
    install
    rule = Rule.find_by(workspace_id: scenario.workspace_id, key: "specific_details")
    assert_completed owner_command("disable_rule", { "id" => rule.id }) if rule
    second = scenario.seat(last_polled_at: scenario.database_now)
    task = scenario.task(state: "ready")
    before = scenario.workspace.reload.last_seq

    assert_completed worker(@builder, "claim")
    assert_completed release(@builder, task)
    assert_nil open_refusal(task), "the second builder is connected"
    # Time passes and the second builder stops polling: no command runs.
    second.update_columns(last_polled_at: scenario.database_now - 1.day)

    seq = scenario.workspace.reload.last_seq
    assert_completed owner_command("change_seat", { "id" => second.id, "name" => second.name })
    assert_equal seq, scenario.workspace.reload.last_seq, "an unchanged seat writes no event"
    assert_nil open_refusal(task)

    assert_completed owner_command("change_seat", { "id" => second.id, "name" => "Renamed builder" })
    assert open_refusal(task), "a change that writes seat.changed re-evaluates the item"
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  test "the gate can record a give-back warning without excluding the builder" do
    install
    task = scenario.task(state: "ready")
    assert_completed worker(@builder, "claim")
    assert_completed release(@builder, task)
    assert open_refusal(task)
    rule = Rule.find_by!(workspace_id: task.workspace_id, key: "give_back_exclusion")

    assert_completed owner_command("save_rule", save_body(rule, on_fail: "warn").merge("id" => rule.id))
    assert_nil open_refusal(task)
    assert_completed worker(@builder, "claim")
    assert_equal "failed", RuleCheck.find_by!(task_id: task.id, rule_id: rule.id).result
  end

  test "audit uses the task actions that existed when an action-scoped claim rule applied" do
    scenario.rule(key: "give_back_exclusion", origin: "shipped", scope_kind: "action_kinds", scope_values: [ "publish" ])
    task = scenario.task(state: "ready", actions: [ { kind: "send", description: "Send the report." } ])
    before = scenario.workspace.reload.last_seq

    assert_completed worker(@builder, "claim")
    assert_completed release(@builder, task)
    assert_completed worker(@builder, "claim")

    params = { "id" => task.id, "title" => task.title, "details" => "Edited details.",
               "criteria" => [ { "kind" => "review", "text" => "Review the change." } ],
               "actions" => [ { "kind" => "publish", "description" => "Publish the report." } ] }
    assert_completed owner_command("edit_contract", params)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  test "expiry alone never excludes a builder" do
    install
    task = scenario.task(state: "working", builder: @builder)
    task.update_columns(lease_due_at: scenario.database_now - 10)
    assert_completed worker(@builder, "claim")
    assert_nil open_refusal(task)
  end

  test "an explicit review release excludes that reviewer until owner action" do
    install
    task = scenario.task(state: "in_review", builder: @builder)
    first = scenario.seat(role: "reviewer", provider: "codex")
    second = scenario.seat(role: "reviewer", provider: "gemini")
    review = Review.find_by!(task_id: task.id)
    before = scenario.workspace.reload.last_seq

    assert_completed worker(first, "claim_review")
    assert_completed worker(first, "release_review", "id" => review.id)
    assert_nil Leverage::Eligibility.next_review(first)
    assert_refused "not_eligible", worker(first, "claim_review")
    assert_completed worker(second, "claim_review")
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  test "a review offered only to a reviewer who gave it back asks the owner even with the provider rule off" do
    install
    provider = Rule.find_by!(workspace_id: scenario.workspace_id, key: "different_provider_review")
    assert_completed owner_command("disable_rule", { "id" => provider.id })
    reviewer = scenario.seat(role: "reviewer")
    task = scenario.task(state: "in_review", builder: @builder)
    review = Review.find_by!(task_id: task.id)
    before = scenario.workspace.reload.last_seq

    assert_completed worker(reviewer, "claim_review")
    assert_completed worker(reviewer, "release_review", "id" => review.id)
    item = InboxItem.find_by(workspace_id: task.workspace_id, kind: "no_reviewer_eligible", about_id: task.id, state: "open")
    assert item, "the only independent reviewer gave the review back"

    rule_id = item.facts.fetch("rule_id")
    assert_equal "give_back_exclusion", Rule.find(rule_id).key
    assert_completed owner_command("disable_rule", { "id" => rule_id })
    assert_equal "resolved", item.reload.state
    assert_equal "resolved", Leverage::Replay.project(scenario.workspace_id).fetch(:inbox_items).fetch(item.id).fetch("state")
    assert_completed worker(reviewer, "claim_review")
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  test "only a comment from the builder with a live claim renews it while the rule is on" do
    install
    task = scenario.task(state: "working", builder: @builder)
    task.update_columns(lease_due_at: scenario.database_now + 60)
    before = scenario.workspace.reload.last_seq
    old_due = task.reload.lease_due_at
    params = { "id" => task.id, "text" => "A progress note." }

    assert_completed owner_command("add_comment", params)
    assert_equal old_due, task.reload.lease_due_at
    assert_completed worker(@builder, "add_comment", params)
    comment = Event.where(task_id: task.id, type: "comment.added").order(:seq).last
    assert_equal comment.at + 600, task.reload.lease_due_at
    assert_equal 1, RuleCheck.where(task_id: task.id, hook: "comment.added", result: "applied").count

    task.update_columns(lease_due_at: nil, lease_time_left_while_paused: 90)
    assert_completed worker(@builder, "add_comment", params)
    assert_nil task.reload.lease_due_at
    assert_equal 600, task.lease_time_left_while_paused.to_i

    rule = Rule.find_by!(workspace_id: scenario.workspace_id, key: "comment_renews_claim")
    assert_completed owner_command("disable_rule", { "id" => rule.id })
    task.update_columns(lease_due_at: old_due, lease_time_left_while_paused: nil)
    assert_completed worker(@builder, "add_comment", params)
    assert_equal old_due, task.reload.lease_due_at

    task.update_columns(lease_due_at: scenario.database_now - 10)
    assert_refused "lease_expired", worker(@builder, "add_comment", params)
    assert_nil task.reload.lease_due_at
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  test "lease policy selects the connection length on grant and on renewal and leaves the old due time on switch" do
    install
    rule = Rule.find_by(workspace_id: scenario.workspace_id, key: "claim_lease_length")
    assert rule, "the lease length policy is installed"
    task = scenario.task(state: "ready")
    managed = scenario.seat(credential: scenario.credential)
    other = scenario.task(state: "ready")
    before = scenario.workspace.reload.last_seq

    fallback = assert_completed(worker(@builder, "claim"))
    assert_equal 600, claim_length(fallback, @builder)
    deadline = task.reload.lease_due_at
    assert_completed owner_command("enable_rule", { "id" => rule.id })
    assert_equal deadline, task.reload.lease_due_at

    heartbeat = assert_completed(worker(@builder, "heartbeat", "id" => task.id))
    check = Event.where(task_id: task.id, type: "check.finished").order(:seq).last
    assert_equal 2400, Time.iso8601(heartbeat.result.fetch("lease_due_at")) - check.at
    join = Leverage::Reads::JoinInstructions.call(seat: @builder, address: "http://127.0.0.1:41234")
    assert_includes join.fetch(:text), "2400 seconds"
    assert_includes join.fetch(:text), "renews its claim like a heartbeat"

    assert_equal 900, claim_length(assert_completed(worker(managed, "claim")), managed)
    assert_equal other.id, RuleCheck.find_by!(subject_id: managed.id, hook: "lease.length").task_id
    assert_raises(Leverage::Transitions::Invalid) do
      owner_command("save_rule", save_body(rule, parameters: { "app_minutes" => 5, "self_connected_minutes" => 1441 }).merge("id" => rule.id))
    end
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  private

  def install
    Leverage::Timers.apply_workspace(scenario.workspace_id, "install_shipped_rules", at: scenario.database_now)
  end

  def worker(seat, command, params = {})
    T.apply(request(command, params, key: new_key, caller_kind: "seat", caller_id: seat.id, scenario: scenario))
  end

  def release(seat, task)
    worker(seat, "release", "id" => task.id, "reason" => "unable_to_continue")
  end

  def open_refusal(task)
    InboxItem.find_by(workspace_id: scenario.workspace_id, about_id: task.id, kind: "refused_for_every_agent", state: "open")
  end

  def claim_length(outcome, seat)
    claimed = Event.where(workspace_id: scenario.workspace_id, actor_id: seat.id, type: "task.claimed").order(:seq).last
    Time.iso8601(outcome.result.dig("lease", "lease_due_at")) - claimed.at
  end
end
