require "test_helper"

# Directing agents, Floor "Done when": each card's order inside a state, as
# FR-123 says it. Waiting on you comes first, oldest wait first. Starting a
# task, Doing a job, Reviewing, Working and Replying in chat are each ordered
# by the time the work began. agent_floor_test.rb has one seat per state.
#
# Every fixture here moves forward in time: the seats are made first, in an
# order of their own, and each seat's work then begins once, in the order the
# test names. The names are chosen so that no other order of the three cards
# is the right one: by name ascending (Amy, Mid, Zed), by name descending,
# by the order the seats were made (Zed, Amy, Mid), or by the reverse of the
# times (Amy, Zed, Mid). The PRD names no tiebreak for work that began at the
# same instant, so none is asserted.
class AgentFloorOrderTest < CommittingTestCase
  include OpenapiAssertions

  MADE = %w[Zed Amy Mid].freeze
  BEGAN = %w[Mid Zed Amy].freeze

  def floor
    value = JSON.parse(JSON.generate(Leverage::Reads::AgentFloor.call(scenario.workspace_id, since: 1.day.ago)))
    assert_matches_component("AgentFloor", value)
    value
  end

  def connected(**options) = scenario.seat(last_polled_at: scenario.database_now, **options)

  # { name => Seat }, made in MADE's order.
  def seats(**options) = MADE.to_h { |name| [ name, connected(name: name, **options) ] }

  def command(caller, name, params = {})
    kind = caller.is_a?(Seat) ? "seat" : "owner"
    Leverage::Transitions.apply(Leverage::Transitions::Request.new(command: name, workspace_id: scenario.workspace_id,
      caller_kind: kind, caller_id: caller.id, key: SecureRandom.uuid, request_hash: name, params: params))
  end

  # The names of the cards in `state`, in the order the floor gives them.
  def order_of(state)
    cards = floor.fetch("cards").select { |card| card["state"] == state }
    assert_equal BEGAN.size, cards.size, "three #{state} cards"
    since = cards.filter_map { |card| card["since"] }
    assert_equal since.sort, since, "each card's time is no earlier than the one before it"
    cards.map { |card| card.dig("seat", "name") }
  end

  def assert_oldest_first(state) = assert_equal(BEGAN, order_of(state), "#{state}: oldest work first")

  test "Working cards run by the time the work began" do
    by_name = seats
    BEGAN.each { |name| scenario.task(state: "working", builder: by_name.fetch(name)) }
    assert_oldest_first "working"
  end

  # In each test below the plausible wrong time differs from the right one:
  # the things the work hangs on (tasks, jobs, messages) are made in MADE's
  # order, and the work then begins in BEGAN's.

  test "Waiting on you cards run by when the wait began, not when the task was claimed" do
    by_name = seats
    tasks = MADE.to_h { |name| [ name, scenario.task(state: "working", builder: by_name.fetch(name)) ] }
    BEGAN.each { |name| scenario.hold(tasks.fetch(name), reason: "owner_hold", item: false) }
    assert_oldest_first "waiting_on_you"
  end

  test "Starting a task cards run by when the claim was reserved, not when the task was made" do
    by_name = seats
    tasks = MADE.to_h { |name| [ name, scenario.task(state: "ready") ] }
    BEGAN.each do |name|
      scenario.pending_transition(tasks.fetch(name), command: "claim", requester: by_name.fetch(name))
      tasks.fetch(name).update_columns(holder_seat_id: by_name.fetch(name).id)
    end
    assert_oldest_first "starting_a_task"
  end

  test "Doing a job cards run by when the job was claimed, not when it was queued" do
    by_name = seats(role: "planner")
    MADE.each { |name| scenario.job(kind: "contract_draft", task: scenario.task) }
    BEGAN.each { |name| assert command(by_name.fetch(name), "claim_job").completed?, name }
    assert_oldest_first "doing_a_job"
  end

  test "Reviewing cards run by when the review began, not when the task reached review" do
    by_name = seats(role: "reviewer")
    tasks = MADE.to_h { |name| [ name, scenario.task(state: "in_review", builder: connected(name: "Builder of #{name}")) ] }
    BEGAN.each { |name| scenario.review(tasks.fetch(name), reviewer: by_name.fetch(name)) }
    assert_oldest_first "reviewing"
  end

  test "Replying in chat cards run by when the reply began, not when the message was posted" do
    by_name = seats
    by_name.each_value { |seat| assert command(seat, "declare_capabilities", "capabilities" => [ "mention" ]).completed? }
    mentions = MADE.to_h do |name|
      [ name, command(scenario.owner, "post_chat_message", "text" => "Please check, #{name}.", "mentioned_seat_ids" => [ by_name.fetch(name).id ])
        .result.fetch("mention_ids").sole ]
    end
    BEGAN.each { |name| assert command(by_name.fetch(name), "start_mention", "id" => mentions.fetch(name)).completed? }
    assert_oldest_first "replying_in_chat"
  end

  test "the state decides before the time: a wait that began last still precedes older work" do
    by_name = seats
    scenario.task(state: "working", builder: by_name.fetch("Mid"))
    scenario.task(state: "working", builder: by_name.fetch("Amy"))
    scenario.hold(scenario.task(state: "working", builder: by_name.fetch("Zed")), reason: "owner_hold", item: false)
    cards = floor.fetch("cards")
    assert_equal [ [ "Zed", "waiting_on_you" ], [ "Mid", "working" ], [ "Amy", "working" ] ],
      cards.map { |card| [ card.dig("seat", "name"), card["state"] ] }
  end
end
