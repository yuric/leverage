require "test_helper"
require_relative "../support/http_calls"

# FR-124, FR-146, FR-149 and Q29 measure the authenticated Rails HTTP stack through JSON serialization.
class DirectingReadsSpeedTest < CommittingTestCase
  include ActionDispatch::IntegrationTest::Behavior
  include HttpCalls

  SAMPLE_SIZE = 100
  TASK_COUNT = 10_000
  SEED = 146

  test "floor, title search and the full board read on fifty agents and ten thousand tasks" do
    at = scenario.database_now
    projects = 5.times.map { |i| scenario.project(name: "Project #{i}") }
    accounts = %w[claude codex gemini].map.with_index { |provider, i| scenario.credential(provider: provider, strength_rank: i + 1) }
    builders = 45.times.map do |i|
      rank = i % 3 + 1
      login = accounts[rank - 1] if i < 15
      scenario.seat(name: "Builder #{i}", role: i.even? ? "general" : "builder", strength_rank: rank,
        credential: login, run_state: login ? "running" : "stopped", last_polled_at: at)
    end
    checker = scenario.orchestrator(last_polled_at: at)
    active = active_tasks(builders, projects, at)
    titles = Array.new(TASK_COUNT - active.size) { |i| format("Task%04d sample %d", i % 1000, i) }
    titles.each_slice(500).with_index { |slice, batch| insert_ready_tasks(slice, projects, at, batch * 500) }
    expected = expected_offers(builders.drop(4), checker)
    words = (active.map(&:title) + titles).sample(SAMPLE_SIZE, random: Random.new(SEED)).map { |title| title.split.first }
    token = scenario.owner_token
    Seat.where(workspace_id: scenario.workspace_id, credential_id: nil).update_all(last_polled_at: scenario.database_now)
    seq = scenario.workspace.reload.last_seq
    since = at.beginning_of_day.utc.iso8601
    floor_ms = measure("get_agent_floor", token, Array.new(SAMPLE_SIZE) { { since: since } }) do |body, _|
      cards = body.fetch("cards")
      assert_equal 50, cards.size
      assert_equal 15, cards.count { |card| card.dig("seat", "credential_id") }
      assert_equal({ "waiting_on_you" => 2, "working" => 2, "reviewing" => 2, "doing_a_job" => 2, "idle" => 42 }, cards.pluck("state").tally)
      actual = cards.filter_map { |card| [ card.dig("seat", "id"), card.dig("next_build_task", "id") ] if card["next_build_task"] }.to_h
      assert_equal expected, actual
      assert_equal %w[access_request task_budget_reached], cards.filter_map { |card| card.dig("oldest_item", "kind") }.sort
    end
    search_ms = measure("search_workspace", token, words.map { |word| { q: word } }) do |body, query|
      assert body.fetch("results").any? { |hit| hit["kind"] == "task" && hit["name"].start_with?(query.fetch(:q)) }
    end
    probe = active.first
    last_event = Event.where(workspace_id: scenario.workspace_id, task_id: probe.id).order(:seq).last
    expected_change = Leverage::Reads::Shapes.time(last_event.at)
    measure("get_board", token, Array.new(SAMPLE_SIZE)) do |body, _|
      cards = body.fetch("tasks")
      assert_equal TASK_COUNT, cards.size
      assert_equal seq, body.fetch("as_of_seq")
      assert Time.iso8601(body.fetch("as_of")) >= last_event.at
      assert_equal expected_change, cards.find { |card| card.dig("task", "id") == probe.id }.fetch("last_changed_at")
    end
    assert_equal seq, scenario.workspace.reload.last_seq
    assert_operator floor_ms, :<=, 200, "floor p95"
    assert_operator search_ms, :<=, 200, "search p95"
  end

  private

  def active_tasks(builders, projects, at)
    working = builders.first(4).map.with_index do |seat, i|
      scenario.task(state: "working", builder: seat, project: projects.fetch(i), title: "Active#{i} example")
    end
    scenario.hold(working.first, reason: "access")
    scenario.hold(working.second, reason: "budget")
    reviews = 2.times.map do |i|
      task = scenario.task(state: "in_review", project: projects.fetch(i), builder: builders.last, title: "Review#{i} example")
      scenario.review(task, reviewer: scenario.seat(role: "reviewer", last_polled_at: at))
      task
    end
    drafts = 2.times.map do |i|
      task = scenario.task(project: projects.fetch(i), title: "Draft#{i} example")
      scenario.job(kind: "contract_draft", task: task, seat: scenario.planner(last_polled_at: at), state: "claimed")
      task
    end
    working + reviews + drafts
  end

  def expected_offers(available, checker)
    rule = scenario.rule(hook: "task.before_claim")
    top = Task.where(workspace_id: scenario.workspace_id, state: "ready", priority: "high").order(:created_at, :id)
    held = top.first
    scenario.hold(held, reason: "owner_hold", item: false)
    top = top.where.not(id: held.id)
    available.group_by(&:strength_rank).each_with_object({}) do |(rank, seats), offers|
      first, second = top.where(minimum_strength_rank: rank).limit(2)
      excluded = seats.first
      scenario.rule_check(first, rule: rule, result: "failed", subject: excluded, checker: checker,
        input_hash: Leverage::Rules::ClaimGate.hash_for(first, excluded.id))
      seats.each { |seat| offers[seat.id] = seat == excluded ? second.id : first.id }
    end
  end

  # Bulk-insert the same build criteria and three events as Scenario#task(state: "ready").
  def insert_ready_tasks(titles, projects, at, offset)
    workspace = scenario.workspace
    workspace.with_lock do
      seq = workspace.last_seq
      tasks, criteria, events = [], [], []
      titles.each_with_index do |title, i|
        index = offset + i
        # The front of the queue has long runs of each rank. After the top
        # 510 tasks, priorities and ranks vary independently.
        rank = index < 510 ? 3 - index / 170 : index % 3 + 1
        priority = index < 510 ? "high" : %w[high normal low].fetch(index / 3 % 3)
        created = at - (TASK_COUNT - index).seconds
        task = { id: SecureRandom.uuid, workspace_id: workspace.id, project_id: projects[index % projects.size].id }
        criterion_id = SecureRandom.uuid
        tasks << task.merge(title: title, state: "ready", state_changed_at: created, contract_version: 1,
          minimum_strength_rank: rank, created_at: created, priority: priority)
        criteria << { id: criterion_id, workspace_id: workspace.id, task_id: task.fetch(:id),
          position: 1, kind: "build", text: "Review this fixture" }
        receipt = { workspace_id: workspace.id, task_id: task.fetch(:id), project_id: task.fetch(:project_id),
          at: created, effective_at: created, actor_kind: "owner", actor_id: scenario.owner.id, round: 0 }
        events << receipt.merge(seq: seq + 1, type: "task.created", schema_version: 4, payload: {
          state: "backlog", added_action_ids: [], added_criterion_ids: [], imaginarium_entry: nil, mention_id: nil })
        events << receipt.merge(seq: seq + 2, type: "task.contract_changed", schema_version: 1, payload: {
          contract_version: 1, minimum_strength_rank: rank, added_criterion_ids: [ criterion_id ], reset_criterion_ids: [],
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
    puts format("Directing agents %s: p95 %.2f ms (%d in-process HTTP requests, %d tasks, 50 agents, 15 app-run, seed %d)",
      operation, p95_ms, seconds.size, TASK_COUNT, SEED)
    p95_ms
  end
end
