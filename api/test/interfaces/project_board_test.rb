require "test_helper"
require_relative "../support/http_calls"

# GET /v1/board and Read the board (FR-213 to FR-215, ADR 0044, proposed),
# behind LEVERAGE_BOARD_READ_ENABLED. The read opens a snapshot, which
# cannot run inside a test's own transaction, so this is a
# CommittingTestCase that makes its requests through the integration
# session. Every test names the setting it runs under.
class ProjectBoardTest < CommittingTestCase
  include ActionDispatch::IntegrationTest::Behavior
  include OpenapiAssertions
  include HttpCalls

  Board = Leverage::Reads::ProjectBoard
  TASK_KEYS = %w[task_id project_id title state priority round holder builder state_changed_at held].freeze
  SEAT_KEYS = %w[seat_id name].freeze
  PROJECT_KEYS = %w[project_id needs_you_count].freeze

  setup do
    @saved_setting = ENV.fetch("LEVERAGE_BOARD_READ_ENABLED", nil)
    @project = scenario.project(name: "Project A")
    @other = scenario.project(name: "Project B")
    @reader = scenario.seat(role: "orchestrator", may_read_board: true, board_project_ids: [ @project.id ])
    @token = scenario.token_for(@reader)
  end

  teardown { ENV["LEVERAGE_BOARD_READ_ENABLED"] = @saved_setting }

  def setting(value) = ENV["LEVERAGE_BOARD_READ_ENABLED"] = value

  def read_board(query = nil, token: @token)
    call("get_project_board", token: token, query: query)
  end

  def assert_page(query = nil)
    read_board(query)
    assert_response :ok, response.body
    assert_response_matches_contract
    response.parsed_body
  end

  def assert_forbidden(query = nil, token: @token)
    read_board(query, token: token)
    assert_response :conflict
    assert_response_matches_contract
    assert_equal({ "code" => "forbidden", "rule_id" => nil, "reason" => nil }, response.parsed_body)
  end

  def board_read_counts = BoardReadCount.where(seat_id: @reader.id).count

  def entry(body, task) = body.fetch("tasks").find { |row| row.fetch("task_id") == task.id }

  def open_item(task, kind)
    InboxItem.create!(workspace_id: scenario.workspace_id, kind: kind, about_kind: "task", about_id: task.id,
      choices: [], facts: {}, opened_at: Time.current)
  end

  def count_of(body, project = @project)
    body.fetch("projects").find { |row| row.fetch("project_id") == project.id }.fetch("needs_you_count")
  end

  # --- the setting (decision 1) -------------------------------------------------------------------------------

  test "while the setting is off the read is refused forbidden even for a seat with the permission, and writes nothing" do
    [ nil, "", "false", "TRUE", "1" ].each do |value|
      setting(value)
      assert_no_difference [ "Event.count", "BoardReadCount.count" ] do
        assert_forbidden
        assert_forbidden({ "cursor" => "not-a-cursor" })
        assert_forbidden({ "project_id" => @project.id })
      end
    end
  end

  test "while the setting is off the roster, the join instructions and the agent calls are as they were" do
    setting(nil)
    get "/v1/owner/seats", headers: { "Authorization" => "Bearer #{scenario.owner_token}" }
    assert_response :ok
    roster = response.parsed_body
    refute roster.key?("board_read_offered")
    roster.fetch("seats").each { |seat| refute seat.key?("board_read") }
    %w[http mcp].each do |connection|
      call("get_join", token: @token, query: { "connection" => connection })
      assert_response :ok
      text = response.parsed_body.fetch("text")
      refute_match(/board/i, text)
      refute_includes text, @project.id
      # The MCP server adds a gated tool only when gated_operations names it, so
      # its catalog is unchanged while the setting is off. Manage agents is on
      # by default (FR-207), so manage_agents is present.
      assert_equal %w[connection manage_agents models permissions role text], response.parsed_body.keys.sort
    end
  end

  test "while the setting is on the join instructions of every role name the gated call in gated_operations" do
    setting("true")
    Leverage::Roles::DEFINITIONS.each_key do |role|
      seat = scenario.seat(role: role)
      call("get_join", token: scenario.token_for(seat), query: { "connection" => "mcp" })
      assert_response :ok
      assert_response_matches_contract
      assert_equal [ "get_project_board" ], response.parsed_body.fetch("gated_operations"), role
    end
  end

  test "the join instructions gate exactly the operations the interface schema marks x-leverage-gated" do
    marked = Leverage::Contract.openapi.fetch("paths").values.flat_map(&:values)
      .select { |operation| operation.is_a?(Hash) && operation.key?("x-leverage-gated") }
      .map { |operation| operation.fetch("operationId") }
    assert_equal marked.sort, Leverage::Reads::JoinInstructions::GATES.keys.sort
    gate_enum = Leverage::Contract.openapi.dig("components", "schemas", "JoinInstructions", "properties",
      "gated_operations", "items", "enum")
    assert_equal marked.sort, gate_enum.sort
  end

  test "while the setting is off Connect and Change refuse Read the board with invalid_state and change nothing" do
    setting(nil)
    seat = scenario.seat(role: "builder")
    set = { "on" => true, "project_ids" => [ @project.id ] }
    assert_no_difference [ "Seat.count", "Event.count" ] do
      call("connect_seat", token: scenario.owner_token, key: new_key,
        body: { "name" => "Reader", "role" => "orchestrator", "provider" => "claude", "board_read" => set })
      assert_response :conflict
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
      call("change_seat", token: scenario.owner_token, key: new_key, ids: { "id" => seat.id },
        body: { "board_read" => set })
      assert_response :conflict
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    end
    refute seat.reload.may_read_board
    assert_empty seat.board_project_ids
  end

  test "turning the setting off keeps each seat's permission and projects and refuses the call again" do
    setting("true")
    assert_page
    setting(nil)
    assert_forbidden
    @reader.reload
    assert @reader.may_read_board
    assert_equal [ @project.id ], @reader.board_project_ids
  end

  # --- the order of checks (decision 9) -----------------------------------------------------------------------

  test "a seat without the permission, a disabled seat and a project off the list are forbidden, and a bad cursor is malformed, with no count row" do
    setting("true")
    scenario.task(project: @other)
    without = scenario.seat(role: "orchestrator", board_project_ids: [ @project.id ])
    assert_no_difference [ "BoardReadCount.count", "Event.count" ] do
      assert_forbidden(token: scenario.token_for(without))
      # A project that exists but is off the list, one that does not exist
      # and something that is no id at all read the same.
      [ @other.id, SecureRandom.uuid, "not-an-id" ].each { |id| assert_forbidden({ "project_id" => id }) }
      # A bad cursor with a forbidden project is still forbidden: the seat is checked first.
      assert_forbidden({ "project_id" => @other.id, "cursor" => "x" })
      read_board({ "cursor" => "not-a-cursor" })
      assert_response :bad_request
      assert_response_matches_contract
      assert_equal "malformed", response.parsed_body.dig("error", "code")
      @reader.update!(enabled: false)
      assert_forbidden
    end
  end

  test "a seat with the permission and no named project reads an empty board" do
    setting("true")
    @reader.update!(board_project_ids: [])
    scenario.task(project: @project)
    assert_equal({ "projects" => [], "tasks" => [], "next_cursor" => nil }, assert_page)
  end

  # --- the allowlist (decision 4) ---------------------------------------------------------------------------

  test "the answer holds only the allowlisted keys and a seat's name with its token filtered" do
    setting("true")
    token = Leverage::Tokens.issue(:seat)
    credential = scenario.credential
    builder = scenario.seat(role: "builder", name: "Builder #{token}", credential: credential)
    task = scenario.task(state: "working", builder: builder, project: @project, title: "Ship it #{token}",
      details: "Secret details", work_reference: "~/work/secret-reference")
    scenario.task(project: @project, title: "Second")
    scenario.task(project: @other, title: "Project B's task")
    scenario.task(title: "A task without a project")
    body = assert_page
    assert_equal %w[next_cursor projects tasks], body.keys.sort
    body.fetch("projects").each { |row| assert_equal PROJECT_KEYS.sort, row.keys.sort }
    body.fetch("tasks").each do |row|
      assert_equal TASK_KEYS.sort, row.keys.sort
      [ row["holder"], row["builder"] ].compact.each { |seat| assert_equal SEAT_KEYS.sort, seat.keys.sort }
    end
    assert_equal [ @project.id ], body.fetch("projects").pluck("project_id")
    assert_equal [ "Ship it [FILTERED]", "Second" ], body.fetch("tasks").pluck("title")
    row = entry(body, task)
    assert_equal({ "seat_id" => builder.id, "name" => "Builder [FILTERED]" }, row.fetch("holder"))
    assert_equal row.fetch("holder"), row.fetch("builder")
    assert_equal [ "working", "normal", 0, false ], row.values_at("state", "priority", "round", "held")
    [ token, "Secret details", "secret-reference", "Project B", "without a project", "as_of_seq", "last_seq",
      credential.id, "lease", "budget", "spent" ].each { |text| refute_includes response.body, text }
  end

  test "the read writes no event, renews no lease and changes no next item" do
    setting("true")
    task = scenario.task(state: "working", project: @project)
    due = task.lease_due_at
    assert_no_difference [ "Event.count", "Command.count" ] do
      assert_page
    end
    assert_equal due, task.reload.lease_due_at
    assert_equal 1, board_read_counts
  end

  # --- Needs you (decision 6) ---------------------------------------------------------------------------------

  test "every kind of needs_you.json is classified, counted or not, and the counted kinds are the three listed" do
    kinds = Leverage::Contract.needs_you.fetch("items").map { |item| item.fetch("item") }
    assert_equal %w[past_round_limit access_request agent_task_incomplete].sort, Board::COUNTED_KINDS.sort
    assert_empty Board::COUNTED_KINDS & Board::NOT_COUNTED_KINDS, "a kind is counted or not, never both"
    assert_equal kinds.sort, (Board::COUNTED_KINDS + Board::NOT_COUNTED_KINDS).sort,
      "classify every Needs you kind in ProjectBoard (ADR 0044 decision 6)"
  end

  test "each counted kind raises the project's count by one and every other task kind leaves it unchanged" do
    setting("true")
    task = scenario.task(state: "working", project: @project)
    assert_equal 0, count_of(assert_page)
    task_kinds = Leverage::Contract.needs_you.fetch("items").select { |item| item.fetch("about") == "task" }.map { |item| item.fetch("item") }
    task_kinds.each do |kind|
      item = open_item(task, kind)
      expected = Board::COUNTED_KINDS.include?(kind) ? 1 : 0
      assert_equal expected, count_of(assert_page), kind
      item.update!(state: "resolved", resolved_at: Time.current, resolved_by_kind: "app")
      BoardReadCount.where(seat_id: @reader.id).delete_all
    end
    assert_includes task_kinds, "question_passed_on"
    assert_includes task_kinds, "approval"
    # Items of a project, a seat or the workspace are never counted.
    open_item(task, "past_round_limit").update!(about_kind: "project", about_id: @project.id)
    assert_equal 0, count_of(assert_page)
  end

  # --- held tasks are identical (decision 5) ------------------------------------------------------------------

  test "a task held by a limit, a sign-out, a budget, an owner hold or a Pause reads the same" do
    setting("true")
    credential = scenario.credential
    builder = scenario.seat(role: "builder", credential: credential)
    task = scenario.task(state: "working", builder: builder, project: @project)
    unheld = entry(assert_page, task)
    refute unheld.fetch("held")
    seen = []
    [ [ "credential_limit", { credential: credential } ], [ "credential_signed_out", { credential: credential } ],
      [ "budget", {} ], [ "owner_hold", {} ], [ "project_paused", { item: false } ] ].each do |reason, options|
      hold = scenario.hold(task, reason: reason, **options)
      @project.update!(paused: true) if reason == "project_paused"
      body = assert_page
      seen << [ reason, JSON.generate(entry(body, task)), count_of(body) ]
      hold.update!(closed_at: Time.current, closed_by_kind: "app")
      BoardReadCount.where(seat_id: @reader.id).delete_all
    end
    assert_equal 1, seen.map { |_reason, json, count| [ json, count ] }.uniq.size, seen.inspect
    held = JSON.parse(seen.first[1])
    assert held.fetch("held")
    assert_equal unheld.except("held"), held.except("held"), "only held differs from the unheld task"
  end

  # --- no leak through polling --------------------------------------------------------------------------------

  test "events in another project leave the board of this one byte-identical" do
    setting("true")
    scenario.task(state: "working", project: @project)
    assert_page
    before = response.body
    other_task = scenario.task(state: "working", project: @other)
    scenario.hold(other_task, reason: "owner_hold")
    open_item(other_task, "past_round_limit")
    assert_page
    assert_equal before, response.body
  end

  # --- paging and the cursor (decisions 7, 8) -----------------------------------------------------------------

  test "pages follow creation time and id with no task skipped or repeated" do
    setting("true")
    tasks = Array.new(5) { |index| scenario.task(project: @project, title: "Task #{index}") }
    expected = tasks.sort_by { |task| [ task.created_at, task.id ] }.map(&:id)
    seen = []
    cursor = nil
    loop do
      page = Board.call(@reader.reload, cursor: cursor, page_size: 2)
      seen.concat(page.fetch(:tasks).pluck(:task_id))
      cursor = page.fetch(:next_cursor)
      break unless cursor
    end
    assert_equal expected, seen
    assert_equal 3, board_read_counts, "each page counts as one read"
  end

  test "a cursor made by hand, for another seat or list of projects, or with an earlier key is malformed with one body" do
    setting("true")
    task = scenario.task(project: @project)
    b_task = scenario.task(project: @other)
    read_board({ "cursor" => "not-a-cursor" })
    malformed = response.body
    assert_response :bad_request
    other_seat = scenario.seat(role: "orchestrator", may_read_board: true, board_project_ids: [ @project.id ])
    payload = { "t" => b_task.created_at.utc.iso8601(6), "i" => b_task.id, "s" => @reader.id, "p" => [ @project.id ] }
    earlier_key = ActiveSupport::MessageVerifier.new(SecureRandom.hex(64), digest: "SHA256", serializer: JSON)
    cursors = [
      Base64.strict_encode64(JSON.generate(payload)),
      "#{Base64.strict_encode64(JSON.generate(payload))}--#{"0" * 64}",
      Board.make_cursor(other_seat, [ @project.id ], task),
      Board.make_cursor(@reader, [ @project.id, @other.id ], task),
      earlier_key.generate(payload)
    ]
    assert_no_difference "BoardReadCount.count" do
      cursors.each do |cursor|
        read_board({ "cursor" => cursor })
        assert_response :bad_request
        assert_equal malformed, response.body, cursor
      end
    end
    read_board({ "cursor" => Board.make_cursor(@reader, [ @project.id ], task) })
    assert_response :ok
  end

  # --- the rate limit (decision 9) ----------------------------------------------------------------------------

  test "the 31st read in 60 seconds gets 429 with Retry-After, counted in the database, and a read after the window succeeds" do
    setting("true")
    30.times { assert_page }
    assert_equal 30, board_read_counts
    read_board
    assert_response :too_many_requests
    assert_response_matches_contract
    assert_equal "board_read_limit", response.parsed_body.dig("error", "code")
    retry_after = Integer(response.headers.fetch("Retry-After"))
    assert_includes 1..60, retry_after
    assert_equal 30, board_read_counts, "a limited read writes no row"
    BoardReadCount.where(seat_id: @reader.id).update_all([ "read_at = read_at - interval '61 seconds'" ])
    assert_page
    assert_equal 1, board_read_counts, "rows older than the window are dropped"
  end

  # --- the permission (FR-213) -----------------------------------------------------------------------------------

  test "while the setting is on, the roster offers Read the board and Connect and Change set it" do
    setting("true")
    owner = scenario.owner_token
    get "/v1/owner/seats", headers: { "Authorization" => "Bearer #{owner}" }
    assert_response :ok
    assert_response_matches_contract
    roster = response.parsed_body
    assert_equal true, roster.fetch("board_read_offered")
    shown = roster.fetch("seats").find { |seat| seat.fetch("id") == @reader.id }
    assert_equal({ "on" => true, "project_ids" => [ @project.id ] }, shown.fetch("board_read"))

    call("connect_seat", token: owner, key: new_key, body: { "name" => "Plain", "role" => "builder", "provider" => "claude" })
    assert_response :ok
    plain = Seat.find(response.parsed_body.dig("result", "seat_id"))
    refute plain.may_read_board, "off by default"
    call("connect_seat", token: owner, key: new_key, body: { "name" => "Reader", "role" => "general", "provider" => "claude",
      "board_read" => { "on" => true, "project_ids" => [ @project.id, @other.id ] } })
    assert_response :ok
    seat = Seat.find(response.parsed_body.dig("result", "seat_id"))
    assert seat.may_read_board
    assert_equal [ @project.id, @other.id ], seat.board_project_ids

    call("change_seat", token: owner, key: new_key, ids: { "id" => seat.id },
      body: { "board_read" => { "on" => false, "project_ids" => [ @other.id ] } })
    assert_response :ok
    seat.reload
    refute seat.may_read_board
    assert_equal [ @other.id ], seat.board_project_ids

    [ [ SecureRandom.uuid ], [ Scenario.new.project.id ] ].each do |ids|
      call("change_seat", token: owner, key: new_key, ids: { "id" => seat.id },
        body: { "board_read" => { "on" => true, "project_ids" => ids } })
      assert_response :unprocessable_entity
    end
    refute seat.reload.may_read_board
  end

  test "the join instructions list the call and name the projects only for a seat with the permission while the setting is on" do
    setting("true")
    [ [ "http", "GET /v1/board" ], [ "mcp", "get_project_board" ] ].each do |connection, name|
      call("get_join", token: @token, query: { "connection" => connection })
      assert_includes response.parsed_body.fetch("text"), name
      assert_includes response.parsed_body.fetch("text"), @project.id
      call("get_join", token: scenario.token_for(scenario.seat(role: "orchestrator")), query: { "connection" => connection })
      refute_includes response.parsed_body.fetch("text"), name
    end
  end

  test "deleting a project's content takes it off every seat's list" do
    setting("true")
    @reader.update!(board_project_ids: [ @project.id, @other.id ])
    call("delete_project_content", token: scenario.owner_token, ids: { "id" => @project.id }, key: new_key)
    assert_response :ok
    assert_equal [ @other.id ], @reader.reload.board_project_ids
  end

  test "a task whose content was deleted in a listed project stays off the board and out of its count" do
    setting("true")
    kept = scenario.task(project: @project)
    deleted = scenario.task(state: "done", project: @project)
    call("delete_task_content", token: scenario.owner_token, ids: { "id" => deleted.id }, key: new_key)
    assert_response :ok, response.body
    assert deleted.reload.content_deleted_at
    # Deletion cancels the task's items, so this one is opened afterwards:
    # only the read's own filter keeps it out of the count.
    item = open_item(deleted, "past_round_limit")
    assert_equal "open", item.reload.state
    body = assert_page
    assert_equal [ kept.id ], body.fetch("tasks").map { |row| row.fetch("task_id") }
    assert_equal 0, count_of(body)
    deleted.update_columns(content_deleted_at: nil)
    assert_equal 1, count_of(assert_page), "the item counts once the task's content is not deleted"
  end

  test "a project whose content was deleted reads as absent even while it is still on a seat's list" do
    setting("true")
    scenario.task(project: @project)
    open_item(scenario.task(project: @project), "access_request")
    # Deletion takes a project off every list; this checks the read's own
    # guard should a list still name one.
    @project.update_columns(content_deleted_at: Time.current)
    assert_equal({ "projects" => [], "tasks" => [], "next_cursor" => nil }, assert_page)
  end

  test "a task of another workspace that names a listed project is not on the board" do
    setting("true")
    mine = scenario.task(project: @project)
    elsewhere = Scenario.new
    stray = elsewhere.task(project: elsewhere.project(name: "Elsewhere"))
    stray.update_columns(project_id: @project.id)
    InboxItem.create!(workspace_id: elsewhere.workspace_id, kind: "past_round_limit", about_kind: "task",
      about_id: stray.id, choices: [], facts: {}, opened_at: Time.current)
    body = assert_page
    assert_equal [ mine.id ], body.fetch("tasks").map { |row| row.fetch("task_id") }
    assert_equal 0, count_of(body)
  end

  test "the replay passes with count rows present" do
    setting("true")
    scenario.task(state: "working", project: @project)
    3.times { assert_page }
    assert_equal 3, board_read_counts
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end
end
