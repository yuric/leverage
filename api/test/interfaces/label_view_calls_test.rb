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
    body = { "title" => "Agent task", "criteria" => [ { "kind" => "build", "text" => "Add a fixture." },
      { "kind" => "review", "text" => "Check the fixture." } ] }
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
    names = (1..11).map { |number| "Label #{number}" }
    labels = names.map { |name| create_label(name) }
    task = add_task("Ten labels", labels.first(10))
    unlabelled = scenario.task
    seat = scenario.seat(may_create: true)
    token = scenario.token_for(seat)
    criteria = [ { "kind" => "build", "text" => "Add a fixture." }, { "kind" => "review", "text" => "Check the fixture." } ]
    too_long = Array.new(201) { SecureRandom.uuid }
    too_many_names = (1..201).map { |index| "Name #{index}" }
    assert_no_difference [ "Task.count", "TaskLabel.count", "Label.count", "Event.count" ] do
      owner("set_task_labels", id: unlabelled.id, body: { "label_ids" => labels }, status: :conflict)
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
      owner("set_task_labels", id: task, body: { "label_ids" => labels }, status: :conflict)
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
      owner("add_task", body: { "title" => "Too many", "label_ids" => labels }, status: :conflict)
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
      call("create_task", token: token, key: new_key, body: { "title" => "Too many names", "criteria" => criteria, "label_names" => names })
      assert_response :conflict
      assert_response_matches_contract
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")

      owner("set_task_labels", id: task, body: { "label_ids" => too_long }, status: :unprocessable_entity, check_request: false)
      owner("add_task", body: { "title" => "Too many", "label_ids" => too_long }, status: :unprocessable_entity, check_request: false)
      call("create_task", token: token, key: new_key, check_request: false,
        body: { "title" => "Too many names", "criteria" => criteria, "label_names" => too_many_names })
      assert_response :unprocessable_entity
      assert_response_matches_contract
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
    owner("add_tag", id: chosen.id, body: { "kind" => "blocked", "statement" => "Waiting for a sample." })
    scenario.hold(chosen, reason: "budget")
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

  test "each label can match on its own and every other filter must match" do
    project = scenario.project
    elsewhere = scenario.project
    green, blue = create_label("Green"), create_label("Blue")
    green_only = scenario.task(state: "ready", project: project)
    blue_only = scenario.task(state: "ready", project: project)
    both = scenario.task(state: "ready", project: project)
    no_label = scenario.task(state: "ready", project: project)
    wrong_project = scenario.task(state: "ready", project: elsewhere)
    wrong_state = scenario.task(state: "ideas", project: project)
    labels_by_task = { green_only => [ green ], blue_only => [ blue ], both => [ green, blue ],
      wrong_project => [ blue ], wrong_state => [ green ] }
    labels_by_task.each do |task, labels|
      owner("set_task_labels", id: task.id, body: { "label_ids" => labels })
    end
    view = save_view("Ready by colour", { "label_ids" => [ green, blue ], "project_ids" => [ project.id ], "states" => [ "ready" ] })
    page = owner("get_view_tasks", id: view)
    ids = page.fetch("tasks").map { |row| row.dig("task", "id") }
    assert_equal [ green_only.id, blue_only.id, both.id ].sort, ids.sort
    refute_includes ids, no_label.id
    assert_equal 3, page.dig("view", "count")
    assert_equal page.fetch("view"), owner("list_views").fetch("views").sole
  end

  test "save view rejects overlong names and filter arrays at the transport boundary" do
    ids = Array.new(201) { SecureRandom.uuid }
    body = { "name" => "é" * 200, "position" => 0, "filters" => { "project_ids" => ids.first(200) },
      "layout" => "list", "grouping" => "none", "sorting" => "priority" }
    keys = %w[project_ids agent_ids delegate_seat_ids label_ids]
    keys.each do |key|
      owner("save_view", body: body.merge("filters" => { key => ids.first(200) }))
    end
    states = %w[ideas backlog ready working in_review finishing done cancelled]
    priorities = %w[low normal high]
    trimmed = owner("save_view", body: body.merge("name" => "  Trimmed  ",
      "filters" => { "states" => states, "priorities" => priorities })).dig("result", "view_id")
    assert_equal "Trimmed", owner("get_view_tasks", id: trimmed).dig("view", "view", "name")

    assert_no_difference [ "SavedView.count", "Event.count", "Command.count" ] do
      owner("save_view", body: body.merge("name" => "é" * 201), status: :unprocessable_entity, check_request: false)
      owner("save_view", body: body.merge("name" => "  "), status: :unprocessable_entity, check_request: false)
      keys.each do |key|
        [ ids, [ ids.first, ids.first ] ].each do |over_limit|
          owner("save_view", body: body.merge("filters" => { key => over_limit }),
            status: :unprocessable_entity, check_request: false)
        end
      end
      { "states" => states, "priorities" => priorities }.each do |key, values|
        owner("save_view", body: body.merge("filters" => { key => values + [ values.first ] }),
          status: :unprocessable_entity, check_request: false)
      end
    end

    older = SavedView.create!(workspace_id: scenario.workspace_id, name: "é" * 201, filters: { "project_ids" => ids },
      position: 9, layout: "list", grouping: "none", sorting: "priority")
    page = owner("get_view_tasks", id: older.id)
    assert_equal [ older.name, older.filters ], page.dig("view", "view").values_at("name", "filters")
    exported = owner("get_workspace_export").fetch("views").find { |entry| entry.fetch("id") == older.id }
    assert_equal [ older.name, older.filters ], exported.values_at("name", "filters")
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

  test "the view threshold follows the database clock without a command or event" do
    created = scenario.task(state: "ready")
    at = scenario.database_now
    state_changed_at = at - 23.hours
    created.update_columns(state_changed_at: state_changed_at)
    view = save_view("Quiet for a day", { "minimum_hours_in_state" => 24 })
    assert_no_difference [ "Event.count", "Command.count" ] do
      assert_equal 0, owner("get_view_tasks", id: view).dig("view", "count")
      with_database_time(state_changed_at + 24.hours) do
        page = owner("get_view_tasks", id: view)
        assert_equal [ created.id ], page.fetch("tasks").map { |row| row.dig("task", "id") }
        assert_equal 1, owner("list_views").fetch("views").sole.fetch("count")
      end
    end
  end

  test "Last change follows a new task event without changing time in state" do
    first = scenario.task(state: "ready", title: "Changed later")
    second = scenario.task(state: "ready", title: "Reached Ready later")
    owner("add_task_comment", id: first.id, body: { "text" => "A newer change in the thread." })
    last_event = Event.where(workspace_id: scenario.workspace_id, task_id: first.id).order(:seq).last
    id = save_view("Recently changed", {}, sorting: "last_change")
    last_change = owner("get_view_tasks", id: id).fetch("tasks")
    assert_equal [ first.id, second.id ], last_change.map { |row| row.dig("task", "id") }
    assert_equal Leverage::Reads::Shapes.time(last_event.at), last_change.first.fetch("last_changed_at")
    assert_equal Leverage::Reads::Shapes.time(first.reload.state_changed_at), last_change.first.dig("task", "state_changed_at")
    board = owner("get_board")
    assert board.fetch("as_of")
    card = board.fetch("tasks").find { |row| row.dig("task", "id") == first.id }
    assert_equal last_change.first.fetch("last_changed_at"), card.fetch("last_changed_at")
  end

  test "task agent selection prioritizes holder then builder then delegate consistently" do
    holder = scenario.seat
    builder = scenario.seat
    delegate = scenario.seat
    carrying = scenario.task(state: "working", builder: holder)
    carrying.update_columns(builder_seat_id: builder.id, delegate_seat_id: delegate.id)
    no_holder = scenario.task(state: "done", builder: builder)
    no_holder.update_columns(delegate_seat_id: delegate.id)
    delegated = scenario.task(state: "ready")
    owner("set_delegate", id: delegated.id, body: { "delegate_seat_id" => delegate.id })
    ids = { carrying.id => holder.id, no_holder.id => builder.id, delegated.id => delegate.id }
    board = owner("get_board").fetch("tasks")
    assert_equal ids, board.to_h { |row| [ row.dig("task", "id"), row.fetch("agent_id") ] }

    ids.each_with_index do |(task, agent), position|
      view = save_view("By agent #{position}", { "agent_ids" => [ agent ] }, position: position)
      assert_equal [ task ], owner("get_view_tasks", id: view).fetch("tasks").map { |row| row.dig("task", "id") }
    end
    view = save_view("No status flags", { "delegate_seat_ids" => [ nil ], "has_open_blocked_tag" => false, "waiting_on_you" => false })
    assert_empty owner("get_view_tasks", id: view).fetch("tasks")
  end

  test "the board reads General review history once for all Ready tasks" do
    4.times { scenario.task(state: "ready") }
    3.times { scenario.seat(role: "general") }
    reads = []
    observe = lambda do |*, payload|
      bound = payload.fetch(:binds, []).any? { |value| value.respond_to?(:value_for_database) && value.value_for_database == "review.started" }
      reads << payload.fetch(:sql) if bound && payload.fetch(:sql).include?('FROM "events"')
    end
    ActiveSupport::Notifications.subscribed(observe, "sql.active_record") do
      assert_equal 4, owner("get_board").fetch("tasks").size
    end
    assert_equal 1, reads.size, reads.join("\n")
  end

  private

  def with_database_time(at)
    timeline = Leverage::Reads::TaskTimeline
    original = timeline.method(:database_now)
    timeline.define_singleton_method(:database_now) { at }
    yield
  ensure
    timeline.define_singleton_method(:database_now, original)
  end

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

  def save_view(name, filters, id: nil, position: 0, sorting: "time_in_state")
    body = { "id" => id, "name" => name, "filters" => filters, "position" => position, "layout" => "list",
      "grouping" => "label", "sorting" => sorting }.compact
    owner("save_view", body: body).dig("result", "view_id")
  end
end
