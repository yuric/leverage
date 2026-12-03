require "test_helper"
require_relative "token_world"

# Release acceptance (PRD, API tokens that carry out work): "The Candidates
# and Eligibility tests cover a harness that cannot act and one that cannot
# run commands." Candidates' own pairs are in entries/token_work_test.rb
# (FR-072). Eligibility asks Candidates for the seat's first available
# candidate for the task (placed_for?, builder_free?), so a seat the app runs
# on a token whose harness lacks a capability:
#
# - is granted no action lease when the owner approves an outward action of
#   its Finishing task (and is granted one when the harness can act);
# - is not offered a Ready task with a build criterion still to pass when its
#   harness cannot run commands (and is when it can).
class EligibilityCannotActTest < ActiveSupport::TestCase
  include TokenWorld

  E = Leverage::Eligibility

  setup do
    @scenario = Scenario.new(lease_length_seconds: 3600)
  end

  # A builder the app runs on an OpenRouter token (its own credential), the
  # only candidate it has.
  def token_builder
    token = working_token(@scenario)
    @scenario.seat(role: "builder", credential: token, wanted_running: true, run_state: "running")
  end

  # The owner approves the Finishing task's one requested action; the app
  # then grants the builder the action lease only if it can be placed.
  def approve(task)
    action = Action.find_by!(task_id: task.id)
    params = { id: action.id }
    Leverage::Holds.open(@scenario.context, task: task, reason: "owner_approval", action_id: action.id,
      facts: { action_id: action.id })
    request = Leverage::Transitions::Request.new(command: "approve_action", workspace_id: task.workspace_id,
      caller_kind: "owner", caller_id: @scenario.owner.id, key: "key-#{SecureRandom.hex(6)}",
      request_hash: Digest::SHA256.hexdigest(params.to_json), params: params)
    outcome = Leverage::Transitions.apply(request)
    assert outcome.completed?, outcome.refusal&.code
    assert_equal "approved", action.reload.state
    task.reload
  end

  def finishing_for(seat)
    @scenario.finishing_task(builder: seat, holder: false,
      actions: [ { kind: "publish", description: "Made-up post", state: "requested" } ])
  end

  test "a harness that cannot act: approving the outward action grants its builder no action lease" do
    tokens_run_work(can_act: false)
    seat = token_builder
    task = approve(finishing_for(seat))

    assert_equal "finishing", task.state
    assert_nil task.holder_seat_id, "the only candidate cannot act"
  end

  test "a harness that can act: approving the outward action grants its builder the action lease" do
    tokens_run_work(can_act: true)
    seat = token_builder
    task = approve(finishing_for(seat))

    assert_equal seat.id, task.holder_seat_id
  end

  test "a harness that cannot run commands: a Ready task with a build criterion is not offered, with only a review criterion it is" do
    tokens_run_work(can_run_commands: false)
    seat = token_builder
    build = @scenario.task(state: "ready", criteria: %w[build review])

    assert_nil E.next_task(seat), "a build criterion still to pass needs a harness that runs commands"
    assert_not E.may_claim?(seat, :task, task: build)

    review_only = @scenario.task(state: "ready", criteria: %w[review])
    assert_equal review_only.id, E.next_task(seat)&.id
    assert E.may_claim?(seat, :task, task: review_only)
  end

  test "a harness that can run commands is offered the Ready task with a build criterion" do
    tokens_run_work(can_run_commands: true)
    seat = token_builder
    task = @scenario.task(state: "ready", criteria: %w[build review])

    assert_equal task.id, E.next_task(seat)&.id
    assert E.may_claim?(seat, :task, task: task)
  end
end
