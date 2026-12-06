require "test_helper"
require_relative "token_world"

# The answers of Candidates.wait_cause (HE-35), one row per kind of seat
# and credential it weighs (issue #379). The table was written against the
# per-seat reading wait_cause had before it read the builders, their
# credentials and the task's requirements once, and passes unchanged on
# both, so the batched reading gives the same answer as the one it
# replaced: "credential_limit" when at least one builder would be eligible
# for the task but for accounts and every such builder has no available
# candidate rule 3 keeps and none of those signed out; nil otherwise.
class WaitCauseGoldenTest < ActiveSupport::TestCase
  include TokenWorld

  C = Leverage::Candidates

  # A gating that filters the task out of the named seats' claims.
  class Filtering < Leverage::Rules::Engine
    def initialize(seat_ids, task_ids)
      super()
      @seat_ids = seat_ids
      @task_ids = task_ids
    end

    def claimable_filter(seat_id:, kind:)
      excluded = @seat_ids.include?(seat_id) ? @task_ids : []
      Leverage::Gating::ClaimFilter.new(excluded_task_ids: excluded, excluded_review_ids: [])
    end

    # The same filter for many seats, as wait_cause asks it (Gating.claimable_task_filters).
    def claimable_task_filters(seat_ids:)
      seat_ids.to_h { |seat_id| [ seat_id, claimable_filter(seat_id: seat_id, kind: :task) ] }
    end
  end

  setup do
    @scenario = Scenario.new
    @now = @scenario.database_now
  end

  def limited(credential, reset_at: @now + 3600) = @scenario.limit_credential(credential, reset_at: reset_at)

  def ready(**options) = @scenario.task(state: "ready", **options)

  # A builder whose only candidate is limited: eligible, and waiting for a limit.
  def waiting_builder = @scenario.seat(credential: limited(@scenario.credential))

  # A builder whose own credential is available.
  def free_builder = @scenario.seat(credential: @scenario.credential(provider: "codex"))

  # An In review task whose builder is paused, so it never counts itself.
  def in_review = @scenario.task(state: "in_review", builder: @scenario.pause_seat(@scenario.seat(provider: "claude")))

  # A General seat that reviewed task in an earlier round: review.started
  # by it, on a review it has given its verdict on.
  def reviewed_before(general, task)
    review = Review.create!(workspace_id: task.workspace_id, task_id: task.id, round: task.round,
      reviewer_seat_id: general.id, verdict: "failed")
    @scenario.append("review.started", task: task, subject: review, actor_kind: "seat", actor_id: general.id,
      payload: { credential_id: general.credential_id, model: general.model.presence })
  end

  def filter_out(task, *seats)
    Leverage::Gating.implementation = Filtering.new(seats.map(&:id), [ task.id ])
  end

  # [name, expected answer, a block that builds the rows and returns the task]
  GOLDEN = [
    [ "no builder at all", nil, lambda {
      @scenario.seat(role: "reviewer", credential: limited(@scenario.credential))
      ready
    } ],
    [ "a builder that connects on its own (no credential)", nil, lambda {
      @scenario.seat(provider: "claude")
      ready
    } ],
    [ "a builder whose credential is available", nil, lambda {
      free_builder
      ready
    } ],
    [ "the one builder's credential is at its limit", "credential_limit", lambda {
      waiting_builder
      ready
    } ],
    [ "every candidate of every builder is at its limit", "credential_limit", lambda {
      own = limited(@scenario.credential)
      limited(@scenario.credential(provider: "codex"))
      @scenario.seat(credential: own)
      @scenario.seat(credential: limited(@scenario.credential(provider: "grok")))
      ready
    } ],
    [ "a limit with no reset time", "credential_limit", lambda {
      @scenario.seat(credential: limited(@scenario.credential, reset_at: nil))
      ready
    } ],
    [ "a limit whose reset time has passed is available", nil, lambda {
      @scenario.seat(credential: limited(@scenario.credential, reset_at: @now - 60))
      ready
    } ],
    [ "one candidate signed out, the others at their limit", nil, lambda {
      own = limited(@scenario.credential)
      @scenario.sign_out_credential(@scenario.credential(provider: "codex"))
      limited(@scenario.credential(provider: "grok"))
      @scenario.seat(credential: own)
      ready
    } ],
    [ "the seat's own credential signed out", nil, lambda {
      @scenario.seat(credential: @scenario.sign_out_credential(@scenario.credential))
      ready
    } ],
    [ "a signed-out candidate the task's minimum rank passes over", "credential_limit", lambda {
      own = limited(@scenario.credential(provider: "claude", strength_rank: 3))
      @scenario.sign_out_credential(@scenario.credential(provider: "codex", strength_rank: 1))
      @scenario.seat(credential: own, strength_rank: 3)
      ready.tap { |task| task.update_columns(minimum_strength_rank: 3) }
    } ],
    [ "an available candidate the task's minimum rank passes over", "credential_limit", lambda {
      own = limited(@scenario.credential(provider: "claude", strength_rank: 3))
      @scenario.credential(provider: "codex", strength_rank: 1)
      @scenario.seat(credential: own, strength_rank: 3)
      ready.tap { |task| task.update_columns(minimum_strength_rank: 3) }
    } ],
    [ "an available credential above the seat's own is no candidate", "credential_limit", lambda {
      @scenario.credential(provider: "codex")
      waiting_builder
      ready
    } ],
    [ "an available credential below the seat's own is a candidate", nil, lambda {
      own = limited(@scenario.credential)
      @scenario.credential(provider: "codex")
      @scenario.seat(credential: own)
      ready
    } ],
    [ "a credential still being added is no candidate", "credential_limit", lambda {
      own = limited(@scenario.credential)
      @scenario.credential(provider: "codex", added: false)
      @scenario.seat(credential: own)
      ready
    } ],
    [ "a seat whose own credential is still being added takes the added ones below it", nil, lambda {
      own = @scenario.credential(added: false)
      @scenario.credential(provider: "codex")
      @scenario.seat(credential: own)
      ready
    } ],
    [ "a seat whose own credential is of another workspace has no candidate", "credential_limit", lambda {
      seat = @scenario.seat(credential: @scenario.credential)
      seat.update_columns(credential_id: Scenario.new.credential.id)
      ready
    } ],
    [ "an available token with no model is no candidate", "credential_limit", lambda {
      own = limited(@scenario.credential(provider: "claude"))
      tokens_run_work
      working_token(@scenario, model: nil)
      @scenario.seat(credential: own)
      ready
    } ],
    [ "an available token with a model and a ceiling is a candidate", nil, lambda {
      own = limited(@scenario.credential(provider: "claude"))
      tokens_run_work
      working_token(@scenario)
      @scenario.seat(credential: own)
      ready
    } ],
    [ "a paused builder with an available credential does not count", nil, lambda {
      @scenario.pause_seat(free_builder)
      ready
    } ],
    [ "a paused available builder beside a waiting one", "credential_limit", lambda {
      @scenario.pause_seat(free_builder)
      waiting_builder
      ready
    } ],
    [ "a disabled available builder beside a waiting one", "credential_limit", lambda {
      free_builder.update_columns(enabled: false)
      waiting_builder
      ready
    } ],
    [ "a removed available builder beside a waiting one", "credential_limit", lambda {
      @scenario.remove(free_builder)
      waiting_builder
      ready
    } ],
    [ "a paused, a disabled and a removed waiting builder: none counts", nil, lambda {
      @scenario.pause_seat(waiting_builder)
      waiting_builder.update_columns(enabled: false)
      @scenario.remove(waiting_builder)
      ready
    } ],
    [ "an available reviewer, orchestrator and planner beside a waiting builder", "credential_limit", lambda {
      own = @scenario.credential(provider: "codex")
      @scenario.seat(role: "reviewer", credential: own)
      @scenario.orchestrator(credential: own)
      @scenario.planner(credential: own)
      waiting_builder
      ready
    } ],
    [ "an available General seat counts as a builder", nil, lambda {
      waiting_builder
      @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      ready
    } ],
    [ "an available builder that may not work beside a waiting one", "credential_limit", lambda {
      free_builder.update_columns(may_work: false)
      waiting_builder
      ready
    } ],
    [ "an available builder that may not deliver beside a waiting one", "credential_limit", lambda {
      free_builder.update_columns(may_deliver: false)
      waiting_builder
      ready
    } ],
    [ "an available builder too weak for the task beside a waiting one", "credential_limit", lambda {
      @scenario.seat(credential: @scenario.credential(provider: "codex"), strength_rank: 1)
      @scenario.seat(credential: limited(@scenario.credential), strength_rank: 2)
      ready.tap { |task| task.update_columns(minimum_strength_rank: 2) }
    } ],
    [ "a waiting builder too weak for the task", nil, lambda {
      @scenario.seat(credential: limited(@scenario.credential), strength_rank: 1)
      ready.tap { |task| task.update_columns(minimum_strength_rank: 2) }
    } ],
    [ "an available builder holding a task beside a waiting one", "credential_limit", lambda {
      @scenario.task(state: "working", builder: free_builder)
      waiting_builder
      ready
    } ],
    [ "an available builder holding a review beside a waiting one", "credential_limit", lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      @scenario.review(in_review, reviewer: general)
      waiting_builder
      ready
    } ],
    [ "a General seat whose review lease has ended is idle", nil, lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      review = @scenario.review(in_review, reviewer: general)
      review.update_columns(lease_due_at: @now - 60)
      waiting_builder
      ready
    } ],
    [ "an available General seat running a claimed job beside a waiting one", "credential_limit", lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      @scenario.job(kind: "contract_draft", task: @scenario.task, state: "claimed", seat: general)
      waiting_builder
      ready
    } ],
    [ "an available General seat whose job has finished is idle", nil, lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      @scenario.job(kind: "contract_draft", task: @scenario.task, state: "finished", seat: general)
      waiting_builder
      ready
    } ],
    [ "an available builder holding a review whose lease has ended is still busy", "credential_limit", lambda {
      builder = free_builder
      review = @scenario.review(in_review, reviewer: builder)
      review.update_columns(lease_due_at: @now - 60)
      waiting_builder
      ready
    } ],
    [ "an available builder waiting on its Finishing task's outward action beside a waiting one", "credential_limit", lambda {
      builder = free_builder
      task = @scenario.finishing_task(builder: builder, holder: false,
        actions: [ { kind: "publish", description: "Made-up post", state: "approved" } ])
      Hold.where(task_id: task.id).update_all(closed_at: @now)
      waiting_builder
      ready
    } ],
    [ "an available General seat waiting on its Finishing task's outward action beside a waiting one", "credential_limit",
      lambda {
        general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
        task = @scenario.finishing_task(builder: general, holder: false,
          actions: [ { kind: "publish", description: "Made-up post", state: "approved" } ])
        Hold.where(task_id: task.id).update_all(closed_at: @now)
        waiting_builder
        ready
      } ],
    [ "an available General seat holding a Working task whose lease has ended is idle", nil, lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      @scenario.task(state: "working", builder: general).update_columns(lease_due_at: @now - 60)
      waiting_builder
      ready
    } ],
    [ "an available General seat holding a Working task whose lease is live", "credential_limit", lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      @scenario.task(state: "working", builder: general).update_columns(lease_due_at: @now + 600)
      waiting_builder
      ready
    } ],
    [ "an available General seat whose claimed job's run deadline has passed is idle", nil, lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      job = @scenario.job(kind: "contract_draft", task: @scenario.task, state: "claimed", seat: general)
      job.update_columns(claimed_at: @now - 30.days)
      waiting_builder
      ready
    } ],
    [ "the task delegated to a waiting builder, an available one beside it", "credential_limit", lambda {
      free_builder
      delegate = waiting_builder
      ready.tap { |task| task.update_columns(delegate_seat_id: delegate.id) }
    } ],
    [ "the task delegated to an available builder", nil, lambda {
      waiting_builder
      delegate = free_builder
      ready.tap { |task| task.update_columns(delegate_seat_id: delegate.id) }
    } ],
    [ "an available General seat that reviewed the task while another builder has not", "credential_limit", lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      waiting_builder
      ready.tap do |task|
        reviewed_before(general, task)
      end
    } ],
    [ "an available General seat that reviewed the task when no other builder may build it", nil, lambda {
      general = @scenario.seat(role: "general", credential: @scenario.credential(provider: "codex"))
      @scenario.seat(credential: limited(@scenario.credential), strength_rank: 1)
      ready.tap do |task|
        task.update_columns(minimum_strength_rank: 2)
        general.update_columns(strength_rank: 2)
        reviewed_before(general, task)
      end
    } ],
    [ "the task's project is paused", nil, lambda {
      waiting_builder
      ready(project: @scenario.project(paused: true))
    } ],
    [ "the task's project is running", "credential_limit", lambda {
      waiting_builder
      ready(project: @scenario.project)
    } ],
    [ "gating filters the available builder out of the claim", "credential_limit", lambda {
      available = free_builder
      waiting_builder
      ready.tap { |task| filter_out(task, available) }
    } ],
    [ "gating filters every waiting builder out of the claim", nil, lambda {
      first = waiting_builder
      second = waiting_builder
      ready.tap { |task| filter_out(task, first, second) }
    } ],
    [ "an ineligible available builder and an eligible waiting one", "credential_limit", lambda {
      @scenario.pause_seat(free_builder)
      free_builder.update_columns(may_work: false)
      waiting_builder
      ready
    } ],
    [ "an eligible available builder and an eligible waiting one", nil, lambda {
      waiting_builder
      free_builder
      ready
    } ],
    [ "FR-072: the only candidate's harness cannot run commands, a build criterion open", "credential_limit", lambda {
      tokens_run_work(can_run_commands: false)
      @scenario.seat(credential: working_token(@scenario))
      ready(criteria: %w[build review])
    } ],
    [ "FR-072: the only candidate's harness cannot run commands, no build criterion", nil, lambda {
      tokens_run_work(can_run_commands: false)
      @scenario.seat(credential: working_token(@scenario))
      ready(criteria: %w[review])
    } ],
    [ "FR-072: a candidate whose harness cannot run commands is signed out", "credential_limit", lambda {
      tokens_run_work(can_run_commands: false)
      own = limited(@scenario.credential(provider: "claude"))
      @scenario.sign_out_credential(working_token(@scenario))
      @scenario.seat(credential: own)
      ready(criteria: %w[build review])
    } ],
    [ "FR-072: the only candidate's harness cannot act, an approved outward action", "credential_limit", lambda {
      tokens_run_work(can_act: false)
      @scenario.seat(credential: working_token(@scenario))
      ready(actions: [ { kind: "publish", description: "Made-up post" } ])
        .tap { |task| Action.where(task_id: task.id).update_all(state: "approved") }
    } ],
    [ "FR-072: the only candidate's harness cannot act, the outward action not yet approved", nil, lambda {
      tokens_run_work(can_act: false)
      @scenario.seat(credential: working_token(@scenario))
      ready(actions: [ { kind: "publish", description: "Made-up post" } ])
    } ],
    [ "FR-072: a harness that can act and run commands, an approved action and a build criterion", nil, lambda {
      tokens_run_work
      @scenario.seat(credential: working_token(@scenario))
      ready(actions: [ { kind: "publish", description: "Made-up post" } ])
        .tap { |task| Action.where(task_id: task.id).update_all(state: "approved") }
    } ]
  ].freeze

  GOLDEN.each do |name, expected, build|
    test "wait_cause: #{name}" do
      task = instance_exec(&build)

      if expected.nil?
        assert_nil C.wait_cause(task.reload, @now)
      else
        assert_equal expected, C.wait_cause(task.reload, @now)
      end
    end
  end
end
