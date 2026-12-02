require "test_helper"
require_relative "../support/http_calls"

# FR-124/146: the owner's two read-only queries share the HTTP authentication boundary.
class DirectionReadsTest < CommittingTestCase
  include ActionDispatch::IntegrationTest::Behavior
  include OpenapiAssertions
  include HttpCalls

  test "the floor and search require an owner and their query parameters" do
    seat = scenario.seat
    %w[get_agent_floor search_workspace].each do |operation|
      [ nil, scenario.token_for(seat), scenario.helper_token ].each do |token|
        call(operation, token: token)
        assert_response :unauthorized
      end
      call(operation, token: scenario.owner_token)
      assert_response :bad_request
    end
    call("get_agent_floor", token: scenario.owner_token, query: { since: "yesterday" })
    assert_response :bad_request
    call("search_workspace", token: scenario.owner_token, query: { q: [ "ambiguous" ] })
    assert_response :bad_request
  end

  test "search matches only titles and names in this workspace and treats wildcards literally" do
    word = "Fixture_%"
    task = scenario.task(title: "#{word} title")
    project = scenario.project(name: "#{word} project")
    agent = scenario.seat(name: "#{word} agent")
    view = SavedView.create!(workspace_id: scenario.workspace_id, name: "#{word} view", position: 1, layout: "list", sorting: "priority")
    label = Label.create!(workspace_id: scenario.workspace_id, name: "#{word} label", colour: "blue")
    Label.create!(workspace_id: scenario.workspace_id, name: "#{word} removed", colour: "green", removed_at: Time.current)
    scenario.task(details: word)
    scenario.project(goal: word)
    scenario.task(title: "Fixture other")
    hidden = scenario.task(title: word)
    hidden.update!(content_deleted_at: Time.current)
    removed = scenario.seat(name: word)
    removed.update!(removed_at: Time.current)
    Scenario.new.task(title: word)
    assert_no_difference [ "Event.count", "Command.count" ] do
      assert_equal [ [ "task", task.id, task.title ], [ "project", project.id, project.name ],
        [ "view", view.id, view.name ], [ "label", label.id, label.name ], [ "agent", agent.id, agent.name ] ], search(" fixture_% ").map { |row| row.values_at("kind", "id", "name") }
    end
    assert_empty search(" ")
  end

  test "search returns at most twenty grouped results and gives each matching kind room" do
    24.times { |i| scenario.task(title: format("Sample heading %02d", i)) }
    scenario.project(name: "Sample project")
    scenario.seat(name: "Sample agent")
    hits = search("sample")
    assert_equal 20, hits.size
    assert_equal %w[task project agent], hits.map { |row| row.fetch("kind") }.chunk(&:itself).map(&:first)
    assert_equal hits, search("SAMPLE")
  end

  test "floor and search keep committed work byte-for-byte without applying a due lease or polling a seat" do
    builder = scenario.seat(last_polled_at: 4.minutes.ago)
    held = scenario.task(state: "working", builder: builder)
    held.update!(lease_due_at: 1.minute.ago)
    ready = scenario.task(state: "ready")
    scenario.hold(ready, reason: "owner_hold")
    scenario.job(kind: "contract_draft", task: ready)
    scenario.pending_transition(held, command: "submit", requester: builder)
    session = scenario.owner_session
    token = scenario.token_for(session)
    before = workspace_work
    { "get_agent_floor" => { since: scenario.database_now.beginning_of_day.iso8601 },
      "search_workspace" => { q: ready.title } }.each do |operation, query|
      earlier = 15.minutes.ago
      session.update!(last_used_at: earlier)
      call(operation, token: token, query: query)
      assert_response :ok
      assert_response_matches_contract
      assert_equal before, workspace_work, operation
      assert_operator session.reload.last_used_at, :>, earlier
    end
  end

  test "the owner receives a read-only floor with the supplied start of day" do
    assert_no_difference [ "Event.count", "Command.count" ] do
      call("get_agent_floor", token: scenario.owner_token, query: { since: "2026-12-01T00:00:00-07:00" })
      assert_response :ok
      assert_response_matches_contract
    end
  end

  private

  def workspace_work
    models = [ Event, Task, Seat, Job, InboxItem, PendingTransition, Command, RuleCheck, RuleCheckAttempt,
      Hold, Review, Project, Criterion, TaskStep ]
    rows = models.to_h do |model|
      [ model.name, model.where(workspace_id: scenario.workspace_id).order(:id).map(&:attributes) ]
    end
    rows.merge("Workspace" => scenario.workspace.reload.attributes)
  end

  def search(query)
    call("search_workspace", token: scenario.owner_token, query: { q: query })
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.fetch("results")
  end
end
