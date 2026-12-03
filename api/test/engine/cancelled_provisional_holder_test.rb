require "test_helper"
require_relative "gate_support"
require_relative "entries/gated_flow_support"

# PRD Terms "Holder" (a provisional claimant is the holder) and the Release
# line "Cancelling a task with a pending check withdraws the check, and the
# holder's next call is refused with task_cancelled". Claim#wait sets
# holder_seat_id with no builder lease and no event of its own, so the
# refusal reads the provisional claim from the log as the replay does
# (DB-43): the check.queued of its blocking claim check.
class CancelledProvisionalHolderTest < ActiveSupport::TestCase
  include GateSupport

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner
    @builder = @scenario.seat(role: "builder", credential: @scenario.credential)
  end

  test "cancelling a task under a provisional claim: the claim reads task_cancelled and the seat's next call is refused task_cancelled" do
    with_jobs do
      rule = custom_rule("task.before_claim")
      gating(rule)
      task = @scenario.task(state: "ready")
      assert_equal :pending, command("claim", @builder, {}, key: "provisional-claim").outcome
      assert_equal @builder.id, task.reload.holder_seat_id, "the provisional claimant is the holder (PRD Terms)"
      check = mine(RuleCheck).where(task_id: task.id, rule_id: rule.id).sole

      assert command("cancel", @owner, { "id" => task.id }).completed?

      assert_equal "withdrawn", check.reload.result
      claim = Command.find_by!(workspace_id: @scenario.workspace_id, key: "provisional-claim")
      assert_equal [ "refused", "task_cancelled" ], [ claim.outcome, claim.refusal["code"] ]
      heartbeat = command("heartbeat", @builder, { "id" => task.id }, key: "fresh-heartbeat")
      assert heartbeat.refused?
      assert_equal "task_cancelled", heartbeat.refusal.code
    end
  end
end

# The same through the real pipeline and the real engine, for every call a
# seat makes on the task it holds and for every way a provisional claimant
# loses the task (PRD Terms, Holder; L207, L492, L720). A seat whose
# provisional claim the owner's cancel withdrew is refused task_cancelled;
# a seat whose claim ended before (its check failed or ended in error, it
# released, or another seat claimed the task later) does not hold it and
# is refused not_holder, also once the task is cancelled. After each test
# the log rebuilds the tables (GatedFlowSupport's teardown, DB-43).
class LostProvisionalClaimRefusalsTest < ActiveSupport::TestCase
  include GatedFlowSupport

  CALLS = %w[heartbeat submit report_cost ask_question release].freeze

  setup do
    use_scenario
    @orchestrator = online_orchestrator
    @rule = model_rule(hook: "task.before_claim")
    @task = scenario.task(state: "ready")
    @builder = scenario.seat(role: "builder", name: "Made-up first builder")
    @claim_key = new_key
    assert_equal :pending, seat_command(@builder, "claim", {}, key: @claim_key).outcome
    assert_equal @builder.id, @task.reload.holder_seat_id
    @check = RuleCheck.where(workspace_id: scenario.workspace_id, task_id: @task.id, rule_id: @rule.id).sole
  end

  def params_for(call, task)
    case call
    when "heartbeat" then { "id" => task.id }
    when "submit" then submit_body(task)
    when "report_cost" then { "id" => task.id, "tokens" => 10, "spend" => 0 }
    when "ask_question" then { "id" => task.id, "text" => "Which sample?", "assumption" => "The short one.", "blocking" => false }
    when "release" then { "id" => task.id, "reason" => "stopping" }
    end
  end

  # Every call of CALLS by seat on the task is refused with code and
  # writes no event.
  def assert_every_call_refused(code, seat = @builder, task = @task)
    CALLS.each do |call|
      before = scenario.workspace.reload.last_seq
      outcome = seat_command(seat, call, params_for(call, task))
      assert outcome.refused?, "#{call}: expected refused #{code}, got #{outcome.outcome}"
      assert_equal code, outcome.refusal.code, call
      assert_equal before, scenario.workspace.reload.last_seq, "#{call} wrote no event"
    end
  end

  def cancel(task = @task) = assert_completed(owner_command("cancel", { "id" => task.id }))

  # An In review task whose reviewer fails it; its builder paused first
  # when pause_builder, so no fresh lease is granted. Returns [builder,
  # task].
  def failed_review(pause_builder:)
    seat = scenario.seat(role: "builder", name: "Made-up reviewed builder")
    reviewer = scenario.seat(role: "reviewer", name: "Made-up reviewer")
    task = scenario.task(state: "in_review", builder: seat)
    review = scenario.review(task, reviewer: reviewer)
    assert_completed(seat_command(reviewer, "acknowledge_review_briefing", { "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: reviewer, review: review) }))
    assert_completed(owner_command("pause_seat", { "id" => seat.id })) if pause_builder
    failed = Criterion.where(task_id: task.id, kind: "build").pluck(:id)
    assert_completed(seat_command(reviewer, "fail_review", { "id" => review.id, "verdict" => "failed",
      "failed_criteria" => failed, "notes" => "Made-up notes.", "tokens" => 10, "spend" => 0 }))
    [ seat, task ]
  end

  test "cancel under the provisional claim: every call is refused task_cancelled and GET /v1/next tells the claim's outcome" do
    cancel

    assert_equal "withdrawn", @check.reload.result
    row = command_row(@builder, @claim_key)
    assert_equal [ "refused", "task_cancelled" ], [ row.outcome, row.refusal&.fetch("code") ]
    assert_equal({ "kind" => "command", "id" => @claim_key, "review_id" => nil }, Leverage::Reads::NextItem.call(@builder))
    assert_every_call_refused("task_cancelled")
  end

  test "cancel under a provisional claim with one check passed and one still running: task_cancelled" do
    model_rule(hook: "task.before_claim", name: "Made-up second blocking rule")
    task = scenario.task(state: "ready")
    builder = scenario.seat(role: "builder", name: "Made-up second builder")
    assert_equal :pending, seat_command(builder, "claim").outcome
    assert_equal builder.id, task.reload.holder_seat_id
    checks = RuleCheck.where(workspace_id: scenario.workspace_id, task_id: task.id)
    assert_equal 2, checks.count
    answer_next(@orchestrator, PASSED) until checks.where(result: "passed").exists?
    assert_equal 1, checks.where(result: nil).count, "one check still runs"
    assert_equal builder.id, task.reload.holder_seat_id

    cancel(task)

    assert_every_call_refused("task_cancelled", builder, task)
  end

  test "the check refuses the claim: not_holder, and still not_holder once the task is cancelled" do
    answer_next(@orchestrator, FAILED)
    row = command_row(@builder, @claim_key)
    assert_equal [ "refused", "blocked_by_rule" ], [ row.outcome, row.refusal&.fetch("code") ]
    assert_nil @task.reload.holder_seat_id

    assert_every_call_refused("not_holder")
    cancel
    assert_every_call_refused("not_holder")
  end

  test "the check times out into error: not_holder, and still not_holder once the task is cancelled" do
    error_check(@check)
    assert_nil @task.reload.holder_seat_id
    assert_equal [ "check_error" ], open_holds(@task).map(&:reason)

    assert_every_call_refused("not_holder")
    cancel
    assert_every_call_refused("not_holder")
  end

  test "override, then another seat claims: the first seat is refused not_holder, the new holder task_cancelled" do
    error_check(@check)
    assert_completed(owner_command("override_check", { "id" => @check.id, "reason" => "A made-up reason." }))
    assert_empty open_holds(@task)
    other = scenario.seat(role: "builder", name: "Made-up second builder")
    assert_equal :pending, seat_command(other, "claim").outcome
    assert_equal other.id, @task.reload.holder_seat_id

    assert_every_call_refused("not_holder")
    cancel
    assert_every_call_refused("not_holder")
    assert_every_call_refused("task_cancelled", other)
  end

  test "the claim completes and the builder holds the lease: task_cancelled after a cancel, as before" do
    answer_next(@orchestrator, PASSED)
    assert_equal [ "working", @builder.id ], @task.reload.attributes.values_at("state", "holder_seat_id")

    cancel

    assert_every_call_refused("task_cancelled")
  end

  test "a contract edit returns the builder's task, another seat's claim waits at the cancel: not_holder and task_cancelled" do
    answer_next(@orchestrator, PASSED)
    assert_equal [ "working", @builder.id ], @task.reload.attributes.values_at("state", "holder_seat_id")
    assert_completed(owner_command("edit_contract", contract_body.merge("id" => @task.id)))
    assert_equal "backlog", @task.reload.state
    assert_completed(owner_command("complete_contract", contract_body.merge("id" => @task.id)))
    assert_equal "ready", @task.reload.state
    other = scenario.seat(role: "builder", name: "Made-up second builder")
    assert_equal :pending, seat_command(other, "claim").outcome
    assert_equal other.id, @task.reload.holder_seat_id

    cancel

    assert_every_call_refused("not_holder")
    assert_every_call_refused("task_cancelled", other)
  end

  test "an old lease expiry, then the same seat's claim waits at the cancel: the claim and a fresh heartbeat read task_cancelled" do
    answer_next(@orchestrator, PASSED)
    @task.reload.update_columns(lease_due_at: scenario.database_now - 1)
    assert_completed(timer("builder_lease_expiry", { "task_id" => @task.id }))
    assert_equal [ "ready", nil ], @task.reload.attributes.values_at("state", "holder_seat_id")
    # The first rule's passed check is reused (DB-25); a new rule's check
    # makes the second claim wait.
    model_rule(hook: "task.before_claim", name: "Made-up later blocking rule")
    key = new_key
    assert_equal :pending, seat_command(@builder, "claim", {}, key: key).outcome
    assert_equal @builder.id, @task.reload.holder_seat_id

    cancel

    row = command_row(@builder, key)
    assert_equal [ "refused", "task_cancelled" ], [ row.outcome, row.refusal&.fetch("code") ]
    assert_every_call_refused(row.refusal.fetch("code"))
  end

  test "task.submitted ends the builder's lease: not_holder after a cancel in review" do
    seat = scenario.seat(role: "builder", name: "Made-up submitting builder")
    task = ready_to_submit(seat)
    assert_completed(seat_command(seat, "submit", submit_body(task)))
    assert_equal [ "in_review", nil ], task.reload.attributes.values_at("state", "holder_seat_id")

    cancel(task)

    assert_every_call_refused("not_holder", seat, task)
  end

  test "a failed review's fresh lease makes the builder the holder: task_cancelled" do
    seat, task = failed_review(pause_builder: false)
    assert_equal [ "working", seat.id ], task.reload.attributes.values_at("state", "holder_seat_id")

    cancel(task)

    assert_every_call_refused("task_cancelled", seat, task)
  end

  test "a failed review with no fresh lease, another seat's claim waits at the cancel: not_holder and task_cancelled" do
    seat, task = failed_review(pause_builder: true)
    assert_equal [ "ready", nil ], task.reload.attributes.values_at("state", "holder_seat_id")
    other = scenario.seat(role: "builder", name: "Made-up second builder")
    assert_equal :pending, seat_command(other, "claim").outcome
    assert_equal other.id, task.reload.holder_seat_id

    cancel(task)

    assert_every_call_refused("not_holder", seat, task)
    assert_every_call_refused("task_cancelled", other, task)
  end

  test "a return for rework with no fresh lease, another seat's claim waits at the cancel: not_holder and task_cancelled" do
    seat = scenario.seat(role: "builder", name: "Made-up finishing builder")
    task = scenario.finishing_task(builder: seat, holder: true, actions: [ { state: "approved", description: "Made-up action." } ])
    assert_equal seat.id, task.holder_seat_id
    assert_completed(owner_command("pause_seat", { "id" => seat.id }))
    assert_completed(owner_command("return_for_rework", { "id" => task.id, "criterion_ids" => [] }))
    assert_equal [ "ready", nil ], task.reload.attributes.values_at("state", "holder_seat_id")
    other = scenario.seat(role: "builder", name: "Made-up second builder")
    assert_equal :pending, seat_command(other, "claim").outcome
    assert_equal other.id, task.reload.holder_seat_id

    cancel(task)

    assert_every_call_refused("not_holder", seat, task)
    assert_every_call_refused("task_cancelled", other, task)
  end

  test "a hold opened under the provisional claim lapses it: not_holder after a cancel" do
    assert_completed(owner_command("hold", { "id" => @task.id }))
    assert_nil @task.reload.holder_seat_id

    cancel

    assert_every_call_refused("not_holder")
  end

  test "checks that pass after the seat's login is limited lapse the claim with no task.claimed: not_holder after a cancel" do
    login = scenario.credential(provider: "claude")
    seat = scenario.seat(role: "builder", credential: login, name: "Made-up builder on a login")
    task = scenario.task(state: "ready")
    key = new_key
    assert_equal :pending, seat_command(seat, "claim", {}, key: key).outcome
    assert_equal seat.id, task.reload.holder_seat_id
    scenario.limit_credential(login, reset_at: scenario.database_now + 3600)
    answer_next(@orchestrator, PASSED) while command_row(seat, key).outcome == "pending"
    row = command_row(seat, key)
    assert_equal [ "refused", "invalid_state" ], [ row.outcome, row.refusal&.fetch("code") ]
    assert_nil task.reload.holder_seat_id

    cancel(task)

    assert_every_call_refused("not_holder", seat, task)
  end

  test "a released provisional claim, then a cancel: not_holder" do
    assert_completed(seat_command(@builder, "release", params_for("release", @task)))
    assert_nil @task.reload.holder_seat_id

    cancel

    assert_every_call_refused("not_holder")
  end
end
