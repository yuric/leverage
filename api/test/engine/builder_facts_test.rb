require "test_helper"
require_relative "token_world"

# Eligibility::BuilderFacts answers Eligibility.builder_free? for many
# builders and tasks from reads made once (finding SP-2). Finishing's grant
# entry asks builder_free? again before it grants, so a wrong answer here
# shows in after_command only as wasted statements: these tests compare the
# two directly, for every check builder_free? makes, with one BuilderFacts
# over all the seats and tasks as after_command builds it.
class BuilderFactsTest < ActiveSupport::TestCase
  include TokenWorld

  E = Leverage::Eligibility

  setup do
    @scenario = Scenario.new
    @now = @scenario.database_now
  end

  # Each case is [name, seat, task, builder_free?'s answer]: the answer is
  # asserted too, so that each case is the state it names.
  def assert_same_answers(cases)
    facts = E::BuilderFacts.new(@scenario.workspace_id, cases.map { |row| row[1] }.uniq,
      cases.map { |row| row[2] }.uniq, at: @now)
    cases.each do |name, seat, task, expected|
      seat.reload
      assert_equal expected, E.builder_free?(seat, task, at: @now), "builder_free? for #{name}"
      assert_equal expected, facts.free?(seat, task), "BuilderFacts#free? for #{name}"
    end
  end

  def waiting_task(seat, kind: "send")
    @scenario.finishing_task(builder: seat, holder: false, actions: [ { kind: kind, state: "approved" } ])
  end

  test "it answers as builder_free? for the seat's state and what it holds" do
    other = @scenario.seat(role: "builder")
    cases = {
      "a free builder" => [ @scenario.seat(role: "builder"), true ],
      "a paused builder" => [ @scenario.seat(role: "builder"), false ],
      "a disabled builder" => [ @scenario.seat(role: "builder"), false ],
      "a removed builder" => [ @scenario.seat(role: "builder"), false ],
      "a builder holding a task" => [ @scenario.seat(role: "builder"), false ],
      "a General seat whose lease lapsed" => [ @scenario.seat(role: "general"), false ],
      "a General seat reviewing" => [ @scenario.seat(role: "general"), false ],
      "a General seat whose review has its verdict" => [ @scenario.seat(role: "general"), true ],
      "a General seat running a job" => [ @scenario.seat(role: "general"), false ],
      "a General seat whose job's run is past its deadline" => [ @scenario.seat(role: "general"), true ],
      "a General seat answering a question of a cancelled task" => [ @scenario.seat(role: "general"), true ],
      "a free General seat" => [ @scenario.seat(role: "general"), true ]
    }
    tasks = cases.transform_values { |(seat, _)| waiting_task(seat) }
    seats = cases.transform_values(&:first)
    seats["a paused builder"].update!(paused: true)
    seats["a disabled builder"].update!(enabled: false)
    @scenario.remove(seats["a removed builder"])
    @scenario.task(state: "working", builder: seats["a builder holding a task"])
    @scenario.make_due(@scenario.task(state: "working", builder: seats["a General seat whose lease lapsed"]), at: @now - 60)
    @scenario.review(@scenario.task(state: "in_review", builder: other), reviewer: seats["a General seat reviewing"])
    @scenario.job(kind: "contract_draft", task: @scenario.task, state: "claimed", seat: seats["a General seat running a job"])
    @scenario.job(kind: "contract_draft", task: @scenario.task, state: "claimed",
      seat: seats["a General seat whose job's run is past its deadline"]).update_columns(claimed_at: @now - 30.days)
    @scenario.review(@scenario.task(state: "in_review", builder: other), reviewer: seats["a General seat whose review has its verdict"])
      .update_columns(verdict: "passed")
    # Jobs.held leaves out a question job of an ended task, not other kinds.
    cancelled = @scenario.task(state: "working")
    @scenario.job(kind: "question", task: cancelled, target: @scenario.question(cancelled), state: "claimed",
      seat: seats["a General seat answering a question of a cancelled task"])
    cancelled.update_columns(state: "cancelled", holder_seat_id: nil)

    assert_same_answers(cases.map { |name, (seat, expected)| [ name, seat, tasks.fetch(name), expected ] })
  end

  # A seat's candidates are its own login and every later one (Candidates
  # rule 1), so the available login comes first and the limited one last.
  test "it answers as builder_free? for a seat the app runs, by whether an account is available" do
    on_available = @scenario.seat(role: "builder", credential: @scenario.credential(provider: "claude"))
    limited = @scenario.limit_credential(@scenario.credential(provider: "claude"), reset_at: @now + 3600)
    on_limited = @scenario.seat(role: "builder", credential: limited)

    assert_same_answers([
      [ "a seat with an available account", on_available, waiting_task(on_available), true ],
      [ "a seat whose accounts are all limited", on_limited, waiting_task(on_limited), false ]
    ])
  end

  test "it answers as builder_free? for a task whose minimum rank passes over another group's weak login" do
    own = @scenario.limit_credential(@scenario.credential(provider: "claude"), reset_at: @now + 3600)
    @scenario.credential(provider: "codex", strength_rank: 1)
    seat = @scenario.seat(role: "builder", credential: own, strength_rank: 3)
    weak = waiting_task(seat)
    ranked = waiting_task(seat)
    ranked.update_columns(minimum_strength_rank: 2)

    assert_same_answers([
      [ "a task with no minimum rank", seat, weak, true ],
      [ "a task whose minimum rank is above the other group's login", seat, ranked, false ]
    ])
  end

  test "it answers as builder_free? for a seat on a harness that cannot act" do
    tokens_run_work(can_act: false)
    seat = @scenario.seat(role: "builder", credential: working_token(@scenario))

    assert_same_answers([ [ "an approved outward action on a harness that cannot act", seat, waiting_task(seat), false ] ])
  end

  test "it answers as builder_free? for a seat on a harness that cannot run commands" do
    tokens_run_work(can_run_commands: false)
    seat = @scenario.seat(role: "builder", credential: working_token(@scenario))
    building = @scenario.task(state: "ready")

    assert_same_answers([ [ "a build criterion to pass on a harness that cannot run commands", seat, building, false ] ])
  end

  test "a seat it was told holds a task is busy for its other tasks" do
    seat = @scenario.seat(role: "builder")
    first = waiting_task(seat)
    second = waiting_task(seat)
    facts = E::BuilderFacts.new(@scenario.workspace_id, [ seat ], [ first, second ], at: @now)
    assert facts.free?(seat, first)

    facts.held!(seat)
    refute facts.free?(seat, first)
    refute facts.free?(seat, second)
  end
end
