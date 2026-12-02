require "test_helper"
require_relative "../support/http_calls"

class LabelViewCallsTest < CommittingTestCase
  include ActionDispatch::IntegrationTest::Behavior
  include OpenapiAssertions
  include HttpCalls

  test "labels sort by name, change case or colour, and remove all memberships without erasing saved view filters" do
    oat = create_label("Oat")
    blue = create_label("blue")
    assert_equal [ "blue", "Oat" ], owner("list_labels").fetch("labels").pluck("name")
    owner("create_label", body: { "name" => "BLUE", "colour" => "purple" }, status: :conflict)
    assert_equal "duplicate_name", response.parsed_body.dig("refusal", "code")
    owner("change_label", id: blue, body: { "name" => "Blue", "colour" => "teal" })
    assert_equal({ "id" => blue, "name" => "Blue", "colour" => "teal" }, owner("list_labels").fetch("labels").first)
    first = add_task("First", [ blue, oat ])
    second = scenario.task
    owner("set_task_labels", id: second.id, body: { "label_ids" => [ blue ] })
    view = save_view("By colour", { "label_ids" => [ blue, oat ] })
    assert_equal 2, owner("get_view_tasks", id: view).dig("view", "count")

    owner("remove_label", id: blue)
    assert_equal [], TaskLabel.where(workspace_id: scenario.workspace_id, label_id: blue).pluck(:task_id)
    assert_equal [ oat ], owner("get_task", id: first).fetch("labels").pluck("id")
    empty = owner("get_view_tasks", id: view)
    assert_equal [ [], 0, [ blue ] ], [ empty.fetch("tasks"), *empty.fetch("view").values_at("count", "missing_label_ids") ]
    assert_equal [ blue, oat ], empty.dig("view", "view", "filters", "label_ids")
    assert_equal empty.fetch("view"), owner("list_views").fetch("views").sole
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "creation resolves selected label ids or case-insensitive names under the same command and never creates a label" do
    label = create_label("Existing")
    task = add_task("Owner task", [ label ])
    before = Event.where(workspace_id: scenario.workspace_id).maximum(:seq)
    seat = scenario.seat(may_create: true)
    token = scenario.token_for(seat)
    body = { "title" => "Agent task", "criteria" => [ { "kind" => "build", "statement" => "Add a fixture." } ] }
    call("create_task", token: token, key: new_key, body: body.merge("label_names" => [ "eXiStInG" ]))
    assert_response :ok
    assert_response_matches_contract
    created = response.parsed_body.dig("result", "task_id")
    events = Event.where(workspace_id: scenario.workspace_id, task_id: created).where("seq > ?", before).order(:seq)
    assert_equal [ "task.created", "task.labels_changed" ], events.first(2).map(&:type)
    assert_equal({ "label_ids" => [ label ] }, events.second.payload)
    assert_equal events.first.command_id, events.second.command_id

    assert_no_difference [ "Task.count", "TaskLabel.count", "Label.count", "Event.count" ] do
      call("create_task", token: token, key: new_key, body: body.merge("label_names" => [ "Unknown label" ]))
      assert_response :conflict
      assert_response_matches_contract
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    end
    board = owner("get_board").fetch("tasks").index_by { |row| row.dig("task", "id") }
    assert_equal [ label ], board.fetch(task).fetch("labels").pluck("id")
    assert_equal [ label ], board.fetch(created).fetch("labels").pluck("id")
  end

  test "label limits are command refusals and a different workspace supplies no label" do
    labels = (1..11).map { |number| create_label("Label #{number}") }
    task = add_task("Ten labels", labels.first(10))
    assert_no_difference [ "Task.count", "TaskLabel.count", "Event.count" ] do
      owner("set_task_labels", id: task, body: { "label_ids" => labels }, status: :conflict, check_request: false)
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
      owner("add_task", body: { "title" => "Too many", "label_ids" => labels }, status: :conflict, check_request: false)
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    end
    foreign = Label.create!(workspace_id: Scenario.new.workspace_id, name: "Foreign label", colour: "blue")
    owner("change_label", id: foreign.id, body: { "name" => "Changed", "colour" => "teal" }, status: :not_found)
    owner("remove_label", id: foreign.id, status: :not_found)
    owner("set_task_labels", id: task, body: { "label_ids" => [ foreign.id ] }, status: :conflict)
    assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    assert_equal labels.first(10).sort, owner("get_task", id: task).fetch("labels").pluck("id").sort
  end

  test "view count and tasks use the same workspace query, combine filters, and count a task with two labels once" do
    project = scenario.project
    agent = scenario.seat
    chosen = scenario.task(state: "ready", priority: "high", project: project, title: "Chosen")
    owner("set_delegate", id: chosen.id, body: { "delegate_seat_id" => agent.id })
    first, second = create_label("A"), create_label("B")
    owner("set_task_labels", id: chosen.id, body: { "label_ids" => [ second, first ] })
    owner("add_tag", id: chosen.id, body: { "severity" => "blocked", "statement" => "Waiting for a sample." })
    scenario.hold(chosen, reason: "owner_hold")
    now = scenario.database_now
    chosen.update_columns(state_changed_at: now - 26.hours)
    scenario.task(state: "ready", priority: "high", project: project, title: "No labels")
    cancelled = scenario.task(state: "cancelled", project: project)
    Scenario.new.task(state: "ready")

    filters = { "project_ids" => [ project.id, SecureRandom.uuid ], "agent_ids" => [ agent.id ],
      "delegate_seat_ids" => [ agent.id ], "states" => [ "ready", "working" ], "label_ids" => [ first, second ],
      "priorities" => [ "high" ], "waiting_on_you" => true, "has_open_blocked_tag" => true, "minimum_hours_in_state" => 24 }
    view = save_view("Focus", filters)
    assert_no_difference [ "Event.count", "Command.count" ] do
      page = owner("get_view_tasks", id: view)
      assert_equal [ chosen.id ], page.fetch("tasks").map { |row| row.dig("task", "id") }
      row = page.fetch("tasks").sole
      assert_equal agent.id, row.fetch("agent_id")
      assert_equal [ first, second ], row.fetch("labels").pluck("id")
      assert_in_delta((now - 26.hours).to_f, Time.iso8601(row.dig("task", "state_changed_at")).to_f, 0.001)
      assert_equal [ 1, [] ], page.fetch("view").values_at("count", "missing_label_ids")
      assert_equal page.fetch("view"), owner("list_views").fetch("views").sole
    end

    visible = save_view("Project", { "project_ids" => [ project.id ] }, position: 1)
    refute_includes owner("get_view_tasks", id: visible).fetch("tasks").map { |row| row.dig("task", "id") }, cancelled.id
    save_view("Cancelled in this project", { "project_ids" => [ project.id ], "states" => [ "cancelled" ] }, id: visible, position: 1)
    assert_equal [ cancelled.id ], owner("get_view_tasks", id: visible).fetch("tasks").map { |row| row.dig("task", "id") }
    owner("remove_view", id: visible)
    owner("get_view_tasks", id: visible, status: :not_found)
  end

  test "view ordering keeps the requested save positions and reads are owner-only" do
    first = save_view("One", {}, position: 0)
    second = save_view("Two", {}, position: 1)
    assert_equal first, save_view("Renamed", {}, id: first, position: 2)
    rows = owner("list_views").fetch("views").pluck("view")
    assert_equal [ [ second, "Two", 1 ], [ first, "Renamed", 2 ] ], rows.map { |row| row.values_at("id", "name", "position") }
    seat = scenario.seat
    %w[list_labels list_views get_view_tasks].each do |operation|
      call(operation, token: scenario.token_for(seat), ids: { "id" => first })
      assert_response :unauthorized
    end
    foreign = SavedView.create!(workspace_id: Scenario.new.workspace_id, name: "Private", position: 0, layout: "board", sorting: "priority")
    owner("get_view_tasks", id: foreign.id, status: :not_found)
    owner("remove_view", id: foreign.id, status: :not_found)
    assert_equal %w[view.saved view.saved view.saved], Event.where(workspace_id: scenario.workspace_id, subject_kind: "view").order(:seq).pluck(:type)
  end

  private

  def owner(operation, id: nil, body: nil, status: :ok, check_request: true)
    call(operation, token: scenario.owner_token, key: new_key, ids: { "id" => id }, body: body, check_request: check_request)
    assert_response status
    assert_response_matches_contract
    response.parsed_body
  end

  def create_label(name)
    owner("create_label", body: { "name" => name, "colour" => "blue" }).dig("result", "label_id")
  end

  def add_task(title, ids)
    owner("add_task", body: { "title" => title, "label_ids" => ids }).dig("result", "task_id")
  end

  def save_view(name, filters, id: nil, position: 0)
    body = { "id" => id, "name" => name, "filters" => filters, "position" => position, "layout" => "list",
      "grouping" => "label", "sorting" => "time_in_state" }.compact
    owner("save_view", body: body).dig("result", "view_id")
  end
end
