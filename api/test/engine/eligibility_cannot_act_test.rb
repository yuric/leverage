require "test_helper"
require_relative "token_world"

# Release acceptance (PRD, API tokens that carry out work): "The Candidates
# and Eligibility tests cover a harness that cannot act and one that cannot
# run commands." Candidates' own pairs are in entries/token_work_test.rb
# (FR-072). Eligibility asks Candidates for the seat's first available
# candidate for the task (placed_for?), so a seat the app runs on a token
# whose harness lacks a capability is not offered, and may not claim, a
# Ready task that needs it, and is offered the same task once it does not.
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

  def approve_actions(task) = Action.where(task_id: task.id).update_all(state: "approved")

  test "a harness that cannot act: a Ready task with an approved outward action is not offered, with an unapproved one it is" do
    tokens_run_work(can_act: false)
    seat = token_builder
    task = @scenario.task(state: "ready", criteria: %w[review], actions: [ { kind: "publish", description: "Made-up post" } ])

    assert_equal task.id, E.next_task(seat)&.id, "an action that is not approved needs no harness that acts"
    assert E.may_claim?(seat, :task, task: task)

    approve_actions(task)
    assert_nil E.next_task(seat)
    assert_not E.may_claim?(seat, :task, task: task), "the seat's only candidate cannot act for the approved action"
  end

  test "a harness that can act is offered the same Ready task with the approved outward action" do
    tokens_run_work(can_act: true)
    seat = token_builder
    task = @scenario.task(state: "ready", criteria: %w[review], actions: [ { kind: "publish", description: "Made-up post" } ])
    approve_actions(task)

    assert_equal task.id, E.next_task(seat)&.id
    assert E.may_claim?(seat, :task, task: task)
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
