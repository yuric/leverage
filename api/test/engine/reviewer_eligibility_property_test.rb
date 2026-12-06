require "test_helper"

# Random worlds for "No reviewer is eligible" with reviewers the app runs
# (issue #369): Eligibility.may_review? reads a seat's candidates from the
# workspace's credentials, read once per review, and asks rule 3 with the
# task and the provider rule's answers its ReviewFacts read once. This
# test holds it to the per-seat reading it replaced. In every world:
#
# - may_review?, with one ReviewFacts shared by every seat of the
#   workspace in order, answers as before_may_review? (below, copied from
#   the code before this change), seat by seat;
# - Candidates.first_available for the review, given those facts and
#   their credentials, picks the account it picks reading them itself;
# - ReviewerEligibility's rule_without_reviewer answers as it did with
#   that per-seat may_review?.
#
# The worlds come from a fixed seed, so a failure names a world that
# fails again: run REVIEWER_WORLD=<n> to build only that one.
# REVIEWER_WORLDS sets how many there are.
class ReviewerEligibilityPropertyTest < ActiveSupport::TestCase
  C = Leverage::Candidates
  E = Leverage::Eligibility
  RE = Leverage::ReviewerEligibility
  GiveBack = Leverage::Rules::Checkers::GiveBackExclusion

  SEED = 369
  WORLDS = Integer(ENV.fetch("REVIEWER_WORLDS", "150"))

  # may_review? as it was before ReviewFacts: every read made for the one
  # seat, its candidates read twice.
  def before_may_review?(seat, review, at)
    return false unless seat && Leverage::Roles.acts_as?(seat.role, "reviewer") && seat.enabled && !seat.paused && seat.removed_at.nil?
    return false unless Leverage::Permissions.works?(seat)
    return false if E.built_by(seat).where(task_id: review.task_id).exists?
    return Leverage::Gating.provider_allowed?(task_id: review.task_id, provider: seat.provider) unless seat.credential_id

    account = C.first_available(seat, nil, at)
    !account.nil? && !E.general_cannot_review?(seat, account.provider) &&
      Leverage::Gating.provider_allowed?(task_id: review.task_id, provider: account.provider) &&
      C.first_available(seat, review, at)&.id == account.id
  end

  def before_rule_without_reviewer(review, seats, at, provider, give_back)
    releases = RE.send(:give_back_releases, review, give_back)
    released, others = seats.partition { |seat| releases.key?(seat.id) }
    return if others.any? { |seat| before_may_review?(seat, review, at) }
    return give_back.rule if released.any? { |seat| before_may_review?(seat, review, at) }

    provider
  end

  # Most credentials are at a limit, so that worlds where no reviewer may
  # take the review, or only a late candidate can, are common.
  KINDS = %i[limited limited limited limited limited_no_reset limited_no_reset reset_passed signed_out
             available available not_added].freeze
  LOGINS = %w[claude claude codex codex gemini grok].freeze
  TOKENS = %w[claude_api openai_api openrouter].freeze

  def random_credential(scenario, rng, now, singles)
    provider = (LOGINS + TOKENS).sample(random: rng)
    provider = "codex" if singles.include?(provider)
    singles << provider if Leverage::Providers.single_login?(provider)
    kind = KINDS.sample(random: rng)
    columns = { added: kind != :not_added, strength_rank: [ nil, 1, 2, 3 ].sample(random: rng) }
    credential = if TOKENS.include?(provider)
      scenario.token_credential(provider: provider, model: [ "made-up-model", "made-up-model", nil ].sample(random: rng),
        run_spend_ceiling: [ 5, 5, nil ].sample(random: rng), **columns)
    else
      scenario.credential(provider: provider, **columns)
    end
    case kind
    when :limited then scenario.limit_credential(credential, reset_at: now + 3600)
    when :limited_no_reset then scenario.limit_credential(credential, reset_at: nil)
    when :reset_passed then scenario.limit_credential(credential, reset_at: now - 60)
    when :signed_out then scenario.sign_out_credential(credential)
    else credential
    end
  end

  def random_seat(scenario, rng, credentials)
    role = %w[reviewer reviewer reviewer general general builder].sample(random: rng)
    credential = rng.rand < 0.1 ? nil : credentials.sample(random: rng)
    seat = credential ? scenario.seat(role: role, credential: credential) :
      scenario.seat(role: role, provider: %w[claude codex gemini].sample(random: rng))
    seat.update_columns(may_work: false) if rng.rand < 0.1
    seat.update_columns(enabled: false) if rng.rand < 0.05
    scenario.pause_seat(seat) if rng.rand < 0.05
    scenario.remove(seat) if rng.rand < 0.05
    seat.reload
  end

  def build_world(rng)
    scenario = Scenario.new
    scenario.with_shipped_rules(off: [ "specific_details" ])
    Rule.where(workspace_id: scenario.workspace_id, key: RE::PROVIDER_RULE).update_all(enabled: false) if rng.rand < 0.2
    now = scenario.database_now
    singles = Set.new
    builder_login = scenario.credential(provider: %w[claude codex].sample(random: rng))
    builder = scenario.seat(role: "builder", credential: builder_login)
    task = scenario.task(state: "in_review", builder: builder)
    task.update_columns(minimum_strength_rank: [ nil, nil, 2, 3 ].sample(random: rng))
    credentials = Array.new(rng.rand(1..5)) { random_credential(scenario, rng, now, singles) }
    seats = Array.new(rng.rand(1..6)) { random_seat(scenario, rng, credentials) }
    review = Review.find_by!(task_id: task.id)
    seats.each do |seat|
      if rng.rand < 0.15
        scenario.append("task.claimed", task: task, actor_kind: "seat", actor_id: seat.id,
          payload: { seat_id: seat.id, credential_id: seat.credential_id, model: nil })
      end
      if rng.rand < 0.35
        scenario.append("review.released", task: task, subject: review, actor_kind: "seat", actor_id: seat.id)
      end
    end
    [ scenario, review, now ]
  end

  # Returns the answer, a rule key or nil.
  def check_world(world)
    scenario, review, now = build_world(Random.new(SEED + world))
    where = "world #{world} (seed #{SEED + world})"
    facts = E::ReviewFacts.new(review)
    Seat.where(workspace_id: scenario.workspace_id).order(:created_at, :id).each do |seat|
      assert_equal before_may_review?(seat, review, now), E.may_review?(seat, review, at: now, check_give_back: false, facts: facts),
        "may_review?, #{where}, #{seat.role} seat #{seat.id}"
      next unless seat.credential_id

      batched = C.first_available(seat, review, now, credentials: facts.credentials_for(seat), review_facts: facts)
      assert_equal [ C.first_available(seat, review, now)&.id ], [ batched&.id ], "first_available, #{where}, #{seat.role} seat #{seat.id}"
    end
    seats = RE.send(:reviewers, scenario.workspace_id)
    provider = Rule.find_by(workspace_id: scenario.workspace_id, key: RE::PROVIDER_RULE, enabled: true, removed_at: nil)
    give_back = GiveBack.blocking(scenario.workspace_id)
    expected = before_rule_without_reviewer(review, seats, now, provider, give_back)
    actual = RE.send(:rule_without_reviewer, review, seats, now, provider, give_back)
    assert_equal [ expected&.id ], [ actual&.id ], "rule_without_reviewer, #{where}"
    actual && Rule.find(actual.id).key
  end

  worlds = ENV["REVIEWER_WORLD"] ? [ Integer(ENV["REVIEWER_WORLD"]) ] : (0...WORLDS).to_a
  worlds.each_slice(10) do |slice|
    test "may_review? and rule_without_reviewer answer as the per-seat reading in worlds #{slice.first} to #{slice.last}" do
      slice.each { |world| check_world(world) }
    end
  end

  # World 42 is the first whose answer is the give-back rule's.
  test "the first fifty worlds reach every answer" do
    answers = (0...50).map { |world| check_world(world) }

    assert_includes answers, RE::PROVIDER_RULE
    assert_includes answers, nil
    assert_includes answers, GiveBack::KEY
  end
end
