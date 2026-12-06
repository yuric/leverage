require "test_helper"
require_relative "entries/call_spy"

# The answers "No reviewer is eligible" (ReviewerEligibility's
# rule_without_reviewer) and review claim-next (Eligibility.
# review_and_skipped) give, held equal to the answers they gave before they
# read the provider rule and the task's builders once per review rather than
# once per seat or once per open review (issue #369, the review of #378).
# The "before" answers are the earlier code, kept here as the oracle: a
# per-seat may_review? and a per-review Gating.provider_allowed?. The
# engine is the gating, with the shipped rules.
class ReviewerAnswersTest < ActiveSupport::TestCase
  include CallSpy

  E = Leverage::Eligibility
  RE = Leverage::ReviewerEligibility
  GiveBack = Leverage::Rules::Checkers::GiveBackExclusion

  setup do
    @scenario = Scenario.new
    @rules = @scenario.with_shipped_rules(off: [ "specific_details" ])
    @provider_rule = @rules.find { |rule| rule.key == RE::PROVIDER_RULE }
    @builder = @scenario.seat(role: "builder", credential: @scenario.credential(provider: "claude"))
    @task = @scenario.task(state: "in_review", builder: @builder)
    @review = Review.find_by!(task_id: @task.id)
  end

  # may_review? as it was: every read made for the one seat.
  def before_may_review?(seat, review, at)
    return false unless seat && Leverage::Roles.acts_as?(seat.role, "reviewer") && seat.enabled && !seat.paused && seat.removed_at.nil?
    return false unless Leverage::Permissions.works?(seat)
    return false if E.built_by(seat).where(task_id: review.task_id).exists?
    return Leverage::Gating.provider_allowed?(task_id: review.task_id, provider: seat.provider) unless seat.credential_id

    account = Leverage::Candidates.first_available(seat, nil, at)
    !account.nil? && !E.general_cannot_review?(seat, account.provider) &&
      Leverage::Gating.provider_allowed?(task_id: review.task_id, provider: account.provider) &&
      Leverage::Candidates.first_available(seat, review, at)&.id == account.id
  end

  def before_rule_without_reviewer(review, seats, at, provider, give_back)
    releases = RE.send(:give_back_releases, review, give_back)
    released, others = seats.partition { |seat| releases.key?(seat.id) }
    return if others.any? { |seat| before_may_review?(seat, review, at) }
    return give_back.rule if released.any? { |seat| before_may_review?(seat, review, at) }

    provider
  end

  # review_and_skipped as it was: the provider rule asked once per review.
  def before_review_and_skipped(seat, at)
    return [ nil, [] ] unless E.may_claim?(seat, :review, at: at)

    excluded = Leverage::Gating.claimable_filter(seat_id: seat.id, kind: :review).excluded_review_ids
    provider = Leverage::Providers.seat_review_provider(seat)
    return [ nil, [] ] if E.general_cannot_review?(seat, provider)

    skipped = []
    rule = GiveBack.blocking(seat.workspace_id)
    E.send(:open_reviews, seat).each do |review|
      if excluded.include?(review.id) || !Leverage::Gating.provider_allowed?(task_id: review.task_id, provider: provider)
        skipped << review
      elsif E.placed_for?(seat, review, at)
        return [ review, skipped ] unless rule && E.give_back?(seat, Task.find(review.task_id), review: review, rule: rule)

        skipped << review
      end
    end
    [ nil, skipped ]
  end

  def reviewers
    RE.send(:reviewers, @scenario.workspace_id)
  end

  def provider_rule_on
    Rule.find_by(workspace_id: @scenario.workspace_id, key: RE::PROVIDER_RULE, enabled: true, removed_at: nil)
  end

  # Asserts the answer equals the earlier code's, and is expected (a rule
  # key, or nil when a reviewer may take the review); and that each seat
  # is judged as the earlier per-seat may_review? judges it.
  def assert_rule_without_reviewer(expected, message, review: @review)
    at = @scenario.database_now
    seats = reviewers
    provider = provider_rule_on
    give_back = GiveBack.blocking(@scenario.workspace_id)
    found = RE.send(:rule_without_reviewer, review, seats, at, provider, give_back)

    assert_equal [ before_rule_without_reviewer(review, seats, at, provider, give_back)&.id ], [ found&.id ], message
    found_key = found && Rule.find(found.id).key
    expected ? assert_equal(expected, found_key, message) : assert_nil(found_key, message)
    assert_seats_judged(review, seats, at, message)
  end

  # Each seat is judged as the earlier per-seat may_review? judges it, with
  # one ReviewFacts shared by all of them.
  def assert_seats_judged(review, seats, at, message)
    facts = E::ReviewFacts.new(review)
    seats.each do |seat|
      assert_equal before_may_review?(seat, review, at), E.may_review?(seat, review, at: at, check_give_back: false, facts: facts),
        "#{message}: #{seat.provider} #{seat.role}"
    end
  end

  # may_review? with one ReviewFacts shared by the seats given, in order.
  def judged(review, seats)
    at = @scenario.database_now
    facts = E::ReviewFacts.new(review)
    seats.map { |seat| E.may_review?(seat, review, at: at, check_give_back: false, facts: facts) }
  end

  # A task In review whose builder claims are by the seats given, in
  # order (task.claimed with each seat's own credential, or credential:),
  # and its waiting review.
  def review_built_by(first, *others)
    task = @scenario.task(state: "in_review", builder: first)
    others.each { |seat| claimed(task, seat) }
    Review.find_by!(task_id: task.id)
  end

  def claimed(task, seat, credential_id: seat.credential_id)
    @scenario.append("task.claimed", task: task, actor_kind: "seat", actor_id: seat.id,
      payload: { seat_id: seat.id, credential_id: credential_id, model: nil })
  end

  def provider_rule_off
    @provider_rule.update!(enabled: false)
  end

  def release(seat, review = @review)
    @scenario.append("review.released", task: Task.find(review.task_id), subject: review, actor_kind: "seat", actor_id: seat.id)
  end

  test "with no reviewer the provider rule leaves the review with none" do
    assert_rule_without_reviewer RE::PROVIDER_RULE, "no reviewer"
  end

  test "with every reviewer on the builder's provider group the provider rule leaves the review with none" do
    @scenario.seat(role: "reviewer", provider: "claude")
    @scenario.seat(role: "reviewer", credential: @scenario.credential(provider: "claude"))
    @scenario.seat(role: "reviewer", provider: "claude_api")
    @scenario.seat(role: "general", credential: @scenario.credential(provider: "claude"))
    assert_rule_without_reviewer RE::PROVIDER_RULE, "all on the builder's group"
  end

  test "a mix of reviewers: one of another provider may take the review" do
    @scenario.seat(role: "reviewer", provider: "claude")
    @scenario.seat(role: "reviewer", provider: "codex", may_work: false)
    @scenario.seat(role: "reviewer", provider: "claude_api")
    assert_rule_without_reviewer RE::PROVIDER_RULE, "the only other provider may not work"

    limited = @scenario.credential(provider: "gemini")
    @scenario.seat(role: "reviewer", credential: limited)
    @scenario.limit_credential(limited, reset_at: @scenario.database_now + 3600)
    assert_rule_without_reviewer RE::PROVIDER_RULE, "the other provider's account is limited"

    @scenario.seat(role: "reviewer", credential: @scenario.credential(provider: "grok"))
    assert_rule_without_reviewer nil, "a mix"
  end

  test "a reviewer that built the task is not eligible, whatever its provider" do
    codex = @scenario.seat(role: "reviewer", provider: "codex")
    @scenario.append("task.claimed", task: @task, actor_kind: "seat", actor_id: codex.id,
      payload: { seat_id: codex.id, credential_id: nil, model: nil })
    assert_rule_without_reviewer RE::PROVIDER_RULE, "it built the task"
  end

  # The "built the task" check alone (L455): with the provider rule off,
  # nothing else keeps these reviewers from the review.
  test "with the provider rule off a reviewer that built the task is still not eligible" do
    provider_rule_off
    codex = @scenario.seat(role: "reviewer", provider: "codex")
    claimed(@task, codex)
    assert_rule_without_reviewer nil, "the rule off, the only reviewer built the task"
    assert_equal [ false ], judged(@review, [ codex ])

    other = @scenario.seat(role: "reviewer", provider: "codex")
    assert_equal [ false, true ], judged(@review, [ codex, other ])
    assert_rule_without_reviewer nil, "the rule off, another reviewer did not build it"
  end

  test "a reviewer that was the first of two builders is not eligible" do
    provider_rule_off
    reviewer = @scenario.seat(role: "reviewer", provider: "codex")
    other = @scenario.seat(role: "reviewer", provider: "gemini")
    review = review_built_by(reviewer, @scenario.seat(role: "builder", provider: "grok"))

    assert_equal [ false, true ], judged(review, [ reviewer, other ])
    assert_rule_without_reviewer nil, "the first builder", review: review
  end

  test "a reviewer that was the second of two builders is not eligible" do
    provider_rule_off
    reviewer = @scenario.seat(role: "reviewer", provider: "codex")
    other = @scenario.seat(role: "reviewer", provider: "gemini")
    review = review_built_by(@scenario.seat(role: "builder", provider: "grok"), reviewer)

    assert_equal [ false, true ], judged(review, [ reviewer, other ])
    assert_rule_without_reviewer nil, "the second builder", review: review
  end

  # A General seat built the task on its claude login, which is now
  # limited: its review would run on its codex candidate, a provider the
  # rule allows, so only having built the task keeps it from the review.
  test "a builder whose review would run on another provider's account is not eligible" do
    claude = @scenario.credential(provider: "claude")
    codex = @scenario.credential(provider: "codex")
    general = @scenario.seat(role: "general", credential: claude)
    review = review_built_by(general)
    at = @scenario.database_now
    @scenario.limit_credential(claude, reset_at: at + 3600)
    general.reload

    assert_equal codex.id, Leverage::Candidates.first_available(general, review, at)&.id
    assert Leverage::Gating.provider_allowed?(task_id: review.task_id, provider: "codex")
    assert_equal [ false ], judged(review, [ general ])
    assert_rule_without_reviewer RE::PROVIDER_RULE, "its review account's provider is allowed", review: review

    other = @scenario.seat(role: "reviewer", credential: @scenario.credential(provider: "gemini"))
    assert_equal [ false, true ], judged(review, [ general, other ])
    assert_rule_without_reviewer nil, "another reviewer may", review: review
  end

  # A review read before any builder claim (a Review row not saved): no
  # seat built the task, so every reviewer is judged on the rest.
  test "with no builder claim on the task no reviewer built it" do
    provider_rule_off
    task = @scenario.task(state: "ready")
    review = Review.new(workspace_id: task.workspace_id, task_id: task.id, round: task.round)
    seats = [ @scenario.seat(role: "reviewer", provider: "claude"), @scenario.seat(role: "reviewer", provider: "codex") ]

    refute(seats.any? { |seat| E::ReviewFacts.new(review).built_by?(seat) })
    assert_equal [ true, true ], judged(review, seats)
    assert_seats_judged(review, seats, @scenario.database_now, "no builder claim")
  end

  test "a reviewer whose only account is signed out is not eligible" do
    provider_rule_off
    gemini = @scenario.credential(provider: "gemini")
    reviewer = @scenario.seat(role: "reviewer", credential: gemini)
    Credential.where(workspace_id: @scenario.workspace_id).where.not(id: gemini.id).find_each { |row| @scenario.sign_out_credential(row) }
    @scenario.sign_out_credential(gemini, seat: reviewer)

    assert_equal [ false ], judged(@review, [ reviewer.reload ])
    assert_rule_without_reviewer nil, "the rule off, signed out"
    @provider_rule.update!(enabled: true)
    assert_rule_without_reviewer RE::PROVIDER_RULE, "the rule on, signed out"
  end

  test "the give-back rule leaves the review with none when only the seats it released may take it" do
    codex = @scenario.seat(role: "reviewer", provider: "codex")
    @scenario.seat(role: "reviewer", provider: "claude")
    release(codex)
    assert_rule_without_reviewer GiveBack::KEY, "the give-back released"

    @scenario.seat(role: "reviewer", provider: "gemini")
    assert_rule_without_reviewer nil, "another reviewer was not released"
  end

  test "with the provider rule off any reviewer not released may take the review" do
    provider_rule_off
    @scenario.seat(role: "reviewer", provider: "claude")
    assert_rule_without_reviewer nil, "the rule off"

    Rule.where(workspace_id: @scenario.workspace_id).update_all(enabled: false)
    assert_rule_without_reviewer nil, "every rule off"
  end

  # review_and_skipped over open reviews built by claude, by codex and by
  # gemini, one released by the seat that claims, for reviewers of each
  # provider, with the rules on and off.
  test "review_and_skipped answers as before, with the provider rule asked once per claim" do
    codex_built = @scenario.task(state: "in_review", builder: @scenario.seat(role: "builder", provider: "codex"))
    gemini_built = @scenario.task(state: "in_review", builder: @scenario.seat(role: "builder", provider: "gemini"))
    seats = [
      @scenario.seat(role: "reviewer", provider: "codex"),
      @scenario.seat(role: "reviewer", provider: "claude"),
      @scenario.seat(role: "reviewer", credential: @scenario.credential(provider: "gemini")),
      @scenario.seat(role: "general", provider: "grok")
    ]
    release(seats.first, Review.find_by!(task_id: gemini_built.id))
    release(seats.second, Review.find_by!(task_id: codex_built.id))

    [ [], [ RE::PROVIDER_RULE ], [ GiveBack::KEY ], [ RE::PROVIDER_RULE, GiveBack::KEY ] ].each do |off|
      Rule.where(workspace_id: @scenario.workspace_id).where.not(key: "specific_details").update_all(enabled: true)
      Rule.where(workspace_id: @scenario.workspace_id, key: off).update_all(enabled: false)
      at = @scenario.database_now
      seats.each do |seat|
        expected = before_review_and_skipped(seat, at)
        found = nil
        single = nil
        batch = spy_on(Leverage::Gating, :provider_allowed_by_task) do
          single = spy_on(Leverage::Gating, :provider_allowed?) { found = E.review_and_skipped(seat, at: at) }
        end
        assert_equal [ expected.first&.id, expected.last.map(&:id) ], [ found.first&.id, found.last.map(&:id) ],
          "#{seat.provider}, off: #{off}"
        assert_equal 1, batch.size, "review claim-next asks the provider rule once (#{seat.provider}, off: #{off})"
        # A seat the app runs asks it again in Candidates, rule 3, for the
        # account its review would run on; a seat that connects on its own
        # does not.
        assert_empty single, "review claim-next asked the provider rule per review (#{seat.provider}, off: #{off})" unless seat.credential_id
      end
    end
  end
end
