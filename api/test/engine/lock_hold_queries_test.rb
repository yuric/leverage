require "test_helper"

# What a seat's claim and submit ask the database while they hold the
# workspace lock (issue #369). Every transition holds the lock from its
# first statement to commit (WorkspaceLock), so a statement per open review
# or per connected reviewer makes every other command of the workspace wait
# longer as the workspace grows. With the shipped rules on, as in
# scripts/speed_run.sh, claim_review reads the provider rule once for all
# the open reviews, and submit stops looking for a reviewer at the first
# that may take the review ("No reviewer is eligible", SM-42): neither asks
# more of the database with more open reviews or more reviewers.
class LockHoldQueriesTest < ActiveSupport::TestCase
  T = Leverage::Transitions

  # The statements the block sends, the query cache's answers included: a
  # cached answer costs no round trip but is still built under the lock.
  def statements
    seen = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      seen << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name])
    end
    yield
    seen
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def seat_command(scenario, seat, command, params = {})
    outcome = T.apply(T::Request.new(command: command, workspace_id: scenario.workspace_id, caller_kind: "seat",
      caller_id: seat.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex, params: params))
    assert_equal :completed, outcome.outcome, "#{command}: #{outcome.inspect}"
    outcome
  end

  # A workspace with the shipped rules on ("specific details" off, as the
  # speed run has them), builders on one provider, reviewers on another,
  # and a task In review for each builder.
  def workspace(reviews:, reviewers:)
    scenario = Scenario.new
    scenario.with_shipped_rules(off: [ "specific_details" ])
    builders = Array.new(reviews) { scenario.seat(role: "builder", provider: "claude") }
    seats = Array.new(reviewers) { scenario.seat(role: "reviewer", provider: "codex") }
    builders.each { |builder| scenario.task(state: "in_review", builder: builder) }
    [ scenario, builders, seats ]
  end

  def claim_review_statements(reviews:)
    scenario, _builders, reviewers = workspace(reviews: reviews, reviewers: 1)
    statements { seat_command(scenario, reviewers.first, "claim_review") }
  end

  # A builder claims a Ready task, acknowledges it and passes its build
  # criteria; the statements are those of its submit.
  def submit_statements(reviewers:)
    scenario, = workspace(reviews: 1, reviewers: reviewers)
    builder = scenario.seat(role: "builder", provider: "claude")
    scenario.task(state: "ready")
    claimed = seat_command(scenario, builder, "claim").result.deep_stringify_keys
    id = claimed.dig("task", "id")
    seat_command(scenario, builder, "acknowledge_briefing", { "id" => id, "briefing_hash" => claimed.dig("briefing", "hash") })
    claimed.dig("briefing", "contract", "criteria").select { |criterion| criterion["kind"] == "build" }.each do |criterion|
      ids = { "id" => id, "cid" => criterion.fetch("id") }
      seat_command(scenario, builder, "start_criterion", ids)
      seat_command(scenario, builder, "pass_criterion", ids.merge("evidence" => { "kind" => "link", "value" => "https://example.test/#{id}" }))
    end
    statements do
      seat_command(scenario, builder, "submit", { "id" => id, "handoff_note" => "Done.", "work_reference" => "made-up" })
    end
  end

  test "claim_review asks no more of the database with more open reviews" do
    few = claim_review_statements(reviews: 2)
    many = claim_review_statements(reviews: 8)

    assert_equal few.size, many.size, "claim_review sent #{few.size} statements with 2 open reviews and #{many.size} with 8"
  end

  test "submit asks no more of the database with more connected reviewers" do
    few = submit_statements(reviewers: 2)
    many = submit_statements(reviewers: 8)

    assert_equal few.size, many.size, "submit sent #{few.size} statements with 2 reviewers and #{many.size} with 8"
  end
end
