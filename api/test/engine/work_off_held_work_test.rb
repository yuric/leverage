require "test_helper"
require_relative "gate_support"

# Work on tasks turned off (PRD Permissions; the owner's answer of
# 2026-12-03, "Finish what it holds"): the seat finishes the task it is
# building, the review it holds and the job it holds, and is given no new
# task, review or job. The owner turns the permission off with
# change_seat, as Connect and Change do.
class WorkOffHeldWorkTest < ActiveSupport::TestCase
  include GateSupport

  P = Leverage::PendingTransitions

  setup do
    @scenario = Scenario.new
  end

  def work_off(seat)
    outcome = command("change_seat", @scenario.owner, { "id" => seat.id,
      "permissions" => { "work" => false, "deliver" => true, "create" => true } })
    assert outcome.completed?
    seat.reload
  end

  def offer(seat) = Leverage::Reads::NextItem.call(seat).fetch("kind")

  def assert_done(outcome, name)
    assert outcome.completed?, "#{name}: #{outcome.refusal&.code}"
  end

  def evidence = { "kind" => "link", "value" => "https://example.test/made-up-proof" }

  # --- a held build -------------------------------------------------------

  test "a held build goes on to submit: briefing, heartbeat, criteria, question and cost are accepted" do
    builder = @scenario.seat(role: "general", provider: "codex")
    task = @scenario.task(state: "working", builder: builder)
    work_off(builder)
    assert_equal [ "working", builder.id ], task.reload.values_at(:state, :holder_seat_id)

    assert_done command("acknowledge_briefing", builder, { "id" => task.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: builder) }), "acknowledge_briefing"
    assert_done command("heartbeat", builder, { "id" => task.id }), "heartbeat"
    criterion = Criterion.find_by!(task_id: task.id, kind: "build")
    assert_done command("start_criterion", builder, { "id" => task.id, "cid" => criterion.id }), "start_criterion"
    assert_done command("pass_criterion", builder, { "id" => task.id, "cid" => criterion.id, "evidence" => evidence }),
      "pass_criterion"
    assert_done command("ask_question", builder, { "id" => task.id, "text" => "Which made-up sample?",
      "assumption" => "The first one.", "blocking" => false }), "ask_question"
    assert_done command("report_cost", builder, { "id" => task.id, "tokens" => 1, "spend" => 0 }), "report_cost"
    assert_done command("submit", builder, submit_params(task)), "submit"
    assert_equal "in_review", task.reload.state

    @scenario.task(state: "ready")
    assert_equal "none", offer(builder)
    assert_equal "not_eligible", command("claim", builder).refusal&.code
  end

  test "a held build may ask for access and may be given back" do
    builder = @scenario.seat(role: "builder", provider: "codex")
    task = @scenario.task(state: "working", builder: builder)
    work_off(builder)

    assert_done command("request_access", builder, { "id" => task.id, "description" => "Read the made-up report." }),
      "request_access"
    assert_done command("release", builder, { "id" => task.id, "reason" => "unable_to_continue" }), "release"
    assert_equal [ "ready", nil ], task.reload.values_at(:state, :holder_seat_id)
    assert_equal "not_eligible", command("claim", builder).refusal&.code
  end

  test "a submit that waited on its check completes after Work is turned off" do
    builder = @scenario.seat(role: "builder", provider: "codex")
    with_jobs do
      gating(custom_rule("task.before_submit"))
      task = ready_to_submit(builder)
      assert_equal :pending, command("submit", builder, submit_params(task)).outcome
      key = @key
      work_off(builder)
      check = mine(RuleCheck).sole
      ActiveRecord::Base.transaction(requires_new: true) do
        ctx = @scenario.context
        Leverage::RuleChecks.finish(ctx, check, result: "passed", reason: "Made-up reason.")
        P.reenter(ctx, P.of(task), Leverage::Gating::Trigger.new(kind: :check_finished, rule_check_id: check.id))
      end

      assert_equal "in_review", task.reload.state
      assert_equal "completed", Command.find_by!(key: key).outcome
    end
  end

  # The reserving seat no longer may claim, which re-entry reads as
  # invalid_state (Claim#still_eligible?); the reservation lapses.
  test "a claim that waited on its check is refused once Work is off, and the task stays Ready" do
    builder = @scenario.seat(role: "builder", provider: "codex")
    with_jobs do
      gating(custom_rule("task.before_claim"))
      task = @scenario.task(state: "ready")
      assert_equal :pending, command("claim", builder).outcome
      key = @key
      work_off(builder)
      check = mine(RuleCheck).sole
      ActiveRecord::Base.transaction(requires_new: true) do
        ctx = @scenario.context
        Leverage::RuleChecks.finish(ctx, check, result: "passed", reason: "Made-up reason.")
        P.reenter(ctx, P.of(task), Leverage::Gating::Trigger.new(kind: :check_finished, rule_check_id: check.id))
      end

      assert_equal [ "ready", nil ], task.reload.values_at(:state, :holder_seat_id)
      assert_equal [ "refused", "invalid_state" ], Command.find_by!(key: key).then { |row| [ row.outcome, row.refusal["code"] ] }
      assert_not Event.exists?(task_id: task.id, type: "task.claimed")
    end
  end

  test "approved outward actions of a held build are carried out" do
    builder = @scenario.seat(role: "builder", provider: "codex")
    task = @scenario.finishing_task(builder: builder, actions: [ { kind: "send", state: "approved" } ])
    action = Action.find_by!(task_id: task.id)
    work_off(builder)

    assert_done command("acknowledge_briefing", builder, { "id" => task.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task.reload, seat: builder) }), "acknowledge_briefing"
    assert_done command("start_action", builder, { "id" => task.id, "aid" => action.id }), "start_action"
    assert_done command("report_action_done", builder, { "id" => task.id, "aid" => action.id }), "report_action_done"
    assert_equal "done", task.reload.state
  end

  # --- a held review ------------------------------------------------------

  test "a held review goes on to its verdict, and no other review is offered" do
    reviewer = @scenario.seat(role: "reviewer", provider: "codex")
    task, review = ready_for_verdict(@scenario.seat(role: "builder"), reviewer)
    @scenario.task(state: "in_review")
    work_off(reviewer)

    assert_done command("heartbeat_review", reviewer, { "id" => review.id }), "heartbeat_review"
    assert_done command("pass_review", reviewer, pass_params(review)), "pass_review"
    assert_equal "passed", review.reload.verdict
    assert_not_equal "in_review", task.reload.state

    assert_equal "none", offer(reviewer)
    assert_equal "not_eligible", command("claim_review", reviewer).refusal&.code
  end

  test "a held review may fail the task or be given back" do
    reviewer = @scenario.seat(role: "general", provider: "codex")
    builder = @scenario.seat(role: "builder")
    task, review = ready_for_verdict(builder, reviewer)
    work_off(reviewer)
    body = pass_params(review).merge("verdict" => "failed",
      "failed_criteria" => [ Criterion.find_by!(task_id: task.id, kind: "build").id ])
    assert_done command("fail_review", reviewer, body), "fail_review"
    assert_equal "failed", review.reload.verdict

    other_task, other_review = ready_for_verdict(@scenario.seat(role: "builder"), reviewer)
    assert_equal reviewer.id, other_review.reviewer_seat_id
    assert_done command("release_review", reviewer, { "id" => other_review.id }), "release_review"
    assert_nil other_review.reload.reviewer_seat_id
    assert_equal "in_review", other_task.reload.state
    assert_equal "not_eligible", command("claim_review", reviewer).refusal&.code
  end
end
