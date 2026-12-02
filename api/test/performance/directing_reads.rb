require "test_helper"
require_relative "../support/http_calls"

# FR-124 and FR-146 measure the authenticated reads including JSON serialization.
class DirectingReadsSpeedTest < CommittingTestCase
  include ActionDispatch::IntegrationTest::Behavior
  include HttpCalls

  SAMPLE_SIZE = 100
  TASK_COUNT = 10_000
  SEED = 146

  test "floor and title search meet their p95 on fifty agents and ten thousand tasks" do
    at = scenario.database_now
    projects = 5.times.map { |i| scenario.project(name: "Project #{i}") }
    seats = 50.times.map { |i| scenario.seat(name: "Builder #{i}", last_polled_at: at) }
    working = seats.first(5).map.with_index do |seat, i|
      scenario.task(state: "working", builder: seat, project: projects.fetch(i), title: "Active#{i} example")
    end
    titles = Array.new(TASK_COUNT - working.size) { |i| format("Task%04d sample %d", i % 1000, i) }
    titles.each_slice(500) { |slice| insert_ready_tasks(slice, projects, at) }
    words = (working.map(&:title) + titles).sample(SAMPLE_SIZE, random: Random.new(SEED)).map { |title| title.split.first }
    token = scenario.owner_token
    since = at.beginning_of_day.utc.iso8601
    floor_ms = measure("get_agent_floor", token, Array.new(SAMPLE_SIZE) { { since: since } }) do |body, _|
      cards = body.fetch("cards")
      assert_equal 50, cards.size
      assert_equal 45, cards.count { |card| card.fetch("next_build_task") }
    end
    search_ms = measure("search_workspace", token, words.map { |word| { q: word } }) do |body, query|
      assert body.fetch("results").any? { |hit| hit["kind"] == "task" && hit["name"].start_with?(query.fetch(:q)) }
    end
    assert_operator floor_ms, :<=, 200, "floor p95"
    assert_operator search_ms, :<=, 200, "search p95"
  end

  private

  # Bulk-insert the same build criteria and three events as Scenario#task(state: "ready").
  def insert_ready_tasks(titles, projects, at)
    workspace = scenario.workspace
    workspace.with_lock do
      seq = workspace.last_seq
      tasks, criteria, events = [], [], []
      titles.each_with_index do |title, index|
        task = { id: SecureRandom.uuid, workspace_id: workspace.id, project_id: projects[index % projects.size].id }
        criterion_id = SecureRandom.uuid
        tasks << task.merge(title: title, state: "ready", state_changed_at: at, contract_version: 1,
          priority: %w[high normal low].fetch(index % 3))
        criteria << { id: criterion_id, workspace_id: workspace.id, task_id: task.fetch(:id),
          position: 1, kind: "build", text: "Review this fixture" }
        receipt = { workspace_id: workspace.id, task_id: task.fetch(:id), project_id: task.fetch(:project_id),
          at: at, effective_at: at, actor_kind: "owner", actor_id: scenario.owner.id, round: 0 }
        events << receipt.merge(seq: seq + 1, type: "task.created", schema_version: 4, payload: {
          state: "backlog", added_action_ids: [], added_criterion_ids: [], imaginarium_entry: nil, mention_id: nil })
        events << receipt.merge(seq: seq + 2, type: "task.contract_changed", schema_version: 1, payload: {
          contract_version: 1, minimum_strength_rank: nil, added_criterion_ids: [ criterion_id ], reset_criterion_ids: [],
          removed_criterion_ids: [], added_action_ids: [], removed_action_ids: [] })
        events << receipt.merge(seq: seq + 3, type: "task.ready", schema_version: 1, payload: { wait_cause: nil })
        seq += 3
      end
      Task.insert_all!(tasks)
      Criterion.insert_all!(criteria)
      Event.insert_all!(events)
      workspace.update!(last_seq: seq)
    end
  end

  def measure(operation, token, queries)
    seconds = queries.map do |query|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      call(operation, token: token, query: query)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_response :ok
      yield response.parsed_body, query
      elapsed
    end
    p95_ms = seconds.sort.fetch((0.95 * seconds.size).ceil - 1) * 1000
    puts format("Directing agents %s: p95 %.2f ms (%d requests, %d tasks, 50 agents, seed %d)",
      operation, p95_ms, seconds.size, TASK_COUNT, SEED)
    p95_ms
  end
end
