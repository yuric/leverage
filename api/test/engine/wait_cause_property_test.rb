require "test_helper"

# Random worlds for Candidates.wait_cause (HE-35, issues #379 and #393's
# review): wait_cause reads every builder's eligibility and candidates at
# once, so this test holds each part to the per-seat reading it replaced.
# In every world:
#
# - WaitEligibility#call answers as Eligibility.idle_for_claim? and
#   claim_standing?, the task's project running and Gating.claimable_filter,
#   with some seats' failed claim gates on the task, current or out of
#   date (#396's review);
# - clears_wait? answers as first_available || any_signed_out?;
# - wait_cause answers as the per-seat wait_cause before #393 (per_seat
#   below, copied from it).
#
# The worlds come from a fixed seed, so a failure names a world that
# fails again: run WAIT_CAUSE_WORLD=<n> to build only that one.
# WAIT_CAUSE_WORLDS sets how many there are.
class WaitCausePropertyTest < ActiveSupport::TestCase
  C = Leverage::Candidates
  E = Leverage::Eligibility

  SEED = 379
  WORLDS = Integer(ENV.fetch("WAIT_CAUSE_WORLDS", "150"))

  # wait_cause as it read before #393: every builder, one at a time.
  def per_seat(task, at)
    seats = Seat.where(workspace_id: task.workspace_id, role: Leverage::Roles.roles_acting_as("builder"), enabled: true,
      paused: false, removed_at: nil).order(:created_at, :id).select { |seat| eligible_per_seat?(seat, task, at) }
    return nil if seats.empty?
    return nil if seats.any? { |seat| seat.credential_id.nil? || C.first_available(seat, task, at) }
    return nil if seats.any? { |seat| C.any_signed_out?(seat, task) }

    "credential_limit"
  end

  def eligible_per_seat?(seat, task, at)
    return false unless E.idle_for_claim?(seat, at: at)
    return false unless E.claim_standing?(seat, task)
    return false if task.project_id && Project.where(id: task.project_id, paused: true).exists?

    !Leverage::Gating.claimable_filter(seat_id: seat.id, kind: :task).excluded_task_ids.include?(task.id)
  end

  # Most credentials are at a limit, so that worlds where wait_cause
  # answers credential_limit are common.
  CREDENTIAL_KINDS = %i[limited limited limited limited limited limited_no_reset limited_no_reset reset_passed
                        signed_out available not_added].freeze

  def random_credential(scenario, rng, now)
    kind = CREDENTIAL_KINDS.sample(random: rng)
    credential = scenario.credential(provider: %w[claude codex].sample(random: rng), added: kind != :not_added,
      strength_rank: [ nil, 1, 2, 3 ].sample(random: rng))
    case kind
    when :limited then scenario.limit_credential(credential, reset_at: now + 3600)
    when :limited_no_reset then scenario.limit_credential(credential, reset_at: nil)
    when :reset_passed then scenario.limit_credential(credential, reset_at: now - 60)
    when :signed_out then scenario.sign_out_credential(credential)
    else credential
    end
  end

  def random_seat(scenario, rng, credentials)
    role = %w[builder builder general general reviewer].sample(random: rng)
    credential = rng.rand < 0.05 ? nil : credentials.sample(random: rng)
    seat = credential ? scenario.seat(role: role, credential: credential, strength_rank: rng.rand(1..3)) :
      scenario.seat(role: role, provider: "claude", strength_rank: rng.rand(1..3))
    seat.update_columns(may_work: false) if rng.rand < 0.1
    seat.update_columns(may_deliver: false) if rng.rand < 0.1
    seat.update_columns(enabled: false) if rng.rand < 0.1
    scenario.pause_seat(seat) if rng.rand < 0.1
    scenario.remove(seat) if rng.rand < 0.05
    seat.reload
  end

  # What the seat is busy with, if anything: a task, a review, a job, a
  # Finishing task waiting for it (or not, while a hold is open), or a
  # review of task it started in an earlier round.
  def occupy(scenario, rng, seat, task, now, index)
    case rng.rand(10)
    when 0
      held = scenario.task(state: "working", builder: seat)
      held.update_columns(lease_due_at: [ now - 60, now + 600, nil ].sample(random: rng))
    when 1
      builder = scenario.pause_seat(scenario.seat)
      review = scenario.review(scenario.task(state: "in_review", builder: builder), reviewer: seat)
      review.update_columns(lease_due_at: [ now - 60, now + 600 ].sample(random: rng))
    when 2
      return unless seat.role == "general"

      job = scenario.job(kind: "contract_draft", task: scenario.task, state: %w[claimed finished].sample(random: rng), seat: seat)
      job.update_columns(claimed_at: now - 30.days) if rng.rand < 0.3
    when 3
      review = Review.create!(workspace_id: task.workspace_id, task_id: task.id, round: task.round + 10 + index,
        reviewer_seat_id: seat.id, verdict: "failed")
      scenario.append("review.started", task: task, subject: review, actor_kind: "seat", actor_id: seat.id,
        payload: { credential_id: seat.credential_id, model: seat.model.presence })
    when 4, 5
      finishing = scenario.finishing_task(builder: seat, holder: false,
        actions: [ { kind: "publish", description: "Made-up post", state: %w[approved requested].sample(random: rng) } ])
      Hold.where(task_id: finishing.id).update_all(closed_at: now) if rng.rand < 0.7
    end
  end

  def build_world(rng)
    scenario = Scenario.new
    now = scenario.database_now
    credentials = Array.new(rng.rand(1..3)) { random_credential(scenario, rng, now) }
    project = case rng.rand(10)
    when 0 then scenario.project
    when 1 then scenario.project(paused: true)
    when 2
      scenario.rule(key: "project_budget_pause", origin: "shipped")
      scenario.project(budget: 2, spent: 2)
    end
    seats = Array.new(rng.rand(1..5)) { random_seat(scenario, rng, credentials) }
    task = scenario.task(state: "ready", project: project, criteria: [ %w[build review], %w[review] ].sample(random: rng))
    task.update_columns(minimum_strength_rank: [ nil, 2, 3 ].sample(random: rng))
    task.update_columns(delegate_seat_id: seats.sample(random: rng).id) if rng.rand < 0.15
    seats.each_with_index do |seat, index|
      occupy(scenario, rng, seat, task, now, index) if seat.enabled && seat.removed_at.nil? && !seat.paused
    end
    fail_claims(scenario, rng, task.reload, seats) if rng.rand < 0.4
    [ task.reload, now ]
  end

  # A blocking task.before_claim gate that some seats failed on task: on
  # its current inputs (gating then filters the task out of that seat's
  # claim), on inputs that have changed since (it does not), or overridden
  # by the owner (it does not either).
  def fail_claims(scenario, rng, task, seats)
    rule = scenario.rule(hook: "task.before_claim", on_fail: "block", route: "builder")
    seats.each do |seat|
      next if rng.rand < 0.4

      current = rng.rand < 0.7
      hash = current ? Leverage::Rules::ClaimGate.hash_for(task, seat.id) : SecureRandom.hex(32)
      check = scenario.rule_check(task, rule: rule, result: "failed", subject: seat, input_hash: hash)
      check.update!(overridden_by_user_id: scenario.owner.id, overridden_at: scenario.database_now,
        override_reason: "A made-up reason.") if rng.rand < 0.15
    end
  end

  def check_world(world)
    task, now = build_world(Random.new(SEED + world))
    builders = Seat.where(workspace_id: task.workspace_id, role: Leverage::Roles.roles_acting_as("builder"), enabled: true,
      paused: false, removed_at: nil).order(:created_at, :id).to_a
    batch = C::WaitEligibility.new(task, now, builders)
    credentials = Credential.where(workspace_id: task.workspace_id).order(:position, :id).to_a
    requirements = Leverage::BuildPreview::Requirements.new(task.workspace_id, [ task.id ])
    builders.each do |seat|
      where = "world #{world} (seed #{SEED + world}), #{seat.role} seat #{seat.id}"
      assert_equal eligible_per_seat?(seat, task, now), batch.call(seat), "eligibility, #{where}"
      clears = seat.credential_id.nil? || !C.first_available(seat, task, now).nil? || C.any_signed_out?(seat, task)
      assert_equal clears, C.send(:clears_wait?, seat, task, now, credentials, requirements), "clears_wait?, #{where}"
    end
    expected = per_seat(task, now)
    actual = C.wait_cause(task, now)
    assert_equal expected, actual, "wait_cause, world #{world} (seed #{SEED + world})" unless expected.nil?
    assert_nil actual, "wait_cause, world #{world} (seed #{SEED + world})" if expected.nil?
    expected
  end

  worlds = ENV["WAIT_CAUSE_WORLD"] ? [ Integer(ENV["WAIT_CAUSE_WORLD"]) ] : (0...WORLDS).to_a
  worlds.each_slice(10) do |slice|
    test "wait_cause answers as the per-seat reading in worlds #{slice.first} to #{slice.last}" do
      slice.each { |world| check_world(world) }
    end
  end

  test "the first forty worlds reach both answers" do
    answers = (0...40).map { |world| check_world(world) }

    assert_includes answers, "credential_limit"
    assert_includes answers, nil
  end
end
