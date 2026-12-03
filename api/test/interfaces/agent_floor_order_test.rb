require "test_helper"

# Directing agents, Floor "Done when": each card's order inside a state, as
# FR-123 says it. Waiting on you comes first, oldest wait first. Working (and
# the other work states) are ordered by the time the work began. The PRD
# names no tiebreak; the read breaks a tie by the seat's name, then its id,
# and the tie tests record that. agent_floor_test.rb has one seat per state.
class AgentFloorOrderTest < CommittingTestCase
  include OpenapiAssertions

  def floor
    value = JSON.parse(JSON.generate(Leverage::Reads::AgentFloor.call(scenario.workspace_id, since: 1.day.ago)))
    assert_matches_component("AgentFloor", value)
    value
  end

  def connected(**options) = scenario.seat(last_polled_at: scenario.database_now, **options)

  def names(data) = data.fetch("cards").map { |card| card.dig("seat", "name") }

  # A Working seat whose work began `hours_ago`: the builder's grant, as the
  # floor reads it, is the task's latest task.claimed event.
  def working(name, hours_ago, **options)
    seat = connected(name: name, **options)
    task = scenario.task(state: "working", builder: seat)
    began = scenario.database_now - hours_ago * 3600
    scenario.append("task.claimed", task: task, actor_kind: "seat", actor_id: seat.id, effective_at: began,
      payload: { seat_id: seat.id, credential_id: nil, model: seat.model })
    seat
  end

  # A seat waiting on you since `hours_ago`: an owner hold on its task.
  def waiting(name, hours_ago)
    seat = connected(name: name)
    task = scenario.task(state: "working", builder: seat)
    hold = scenario.hold(task, reason: "owner_hold", item: false)
    hold.update_columns(opened_at: scenario.database_now - hours_ago * 3600)
    seat
  end

  test "Working cards run by the time the work began, whatever the order the seats were made or named in" do
    working("Seat Y", 1)
    working("Seat X", 3)
    working("Seat Z", 2)
    data = floor

    assert_equal [ "working" ] * 3, data["cards"].pluck("state")
    assert_equal [ "Seat X", "Seat Z", "Seat Y" ], names(data), "oldest work first; not by name (X, Y, Z) and not by creation (Y, X, Z)"
    starts = data["cards"].map { |card| Time.iso8601(card.dig("work", "started_at")) }
    assert_equal starts.sort, starts
    assert_equal starts, data["cards"].map { |card| Time.iso8601(card["since"]) }
  end

  test "Waiting on you cards run oldest wait first" do
    waiting("Seat Y", 1)
    waiting("Seat X", 3)
    waiting("Seat Z", 2)
    data = floor

    assert_equal [ "waiting_on_you" ] * 3, data["cards"].pluck("state")
    assert_equal [ "Seat X", "Seat Z", "Seat Y" ], names(data)
  end

  test "the state decides before the time: a later wait still precedes older work" do
    working("Old worker", 5)
    waiting("Recent waiter", 1)
    working("Newer worker", 2)
    data = floor

    assert_equal %w[waiting_on_you working working], data["cards"].pluck("state")
    assert_equal [ "Recent waiter", "Old worker", "Newer worker" ], names(data)
  end

  test "a tie on the time is broken by the seat's name, then by its id" do
    shared = scenario.database_now - 3600
    claim = lambda do |name, id: nil|
      seat = connected(name: name, id: id)
      task = scenario.task(state: "working", builder: seat)
      scenario.append("task.claimed", task: task, actor_kind: "seat", actor_id: seat.id, effective_at: shared,
        payload: { seat_id: seat.id, credential_id: nil, model: seat.model })
      seat
    end
    beta = claim.call("Beta")
    alpha = claim.call("Alpha")
    low_id, high_id = [ SecureRandom.uuid, SecureRandom.uuid ].sort
    twin_high = claim.call("Twin", id: high_id)
    twin_low = claim.call("Twin", id: low_id)
    data = floor

    assert_equal [ "working" ] * 4, data["cards"].pluck("state")
    assert_equal 1, data["cards"].pluck("since").uniq.size, "the four works began at one instant"
    assert_equal [ alpha.id, beta.id, twin_low.id, twin_high.id ], data["cards"].map { |card| card.dig("seat", "id") }
  end
end
