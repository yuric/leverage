require "test_helper"
require_relative "../support/http_calls"

class ImaginariumTasksTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  setup do
    @scenario = Scenario.new
    @token = @scenario.owner_token
    Leverage::Timers.apply_workspace(@scenario.workspace, "install_imaginarium_project", at: @scenario.database_now)
    @project_id = @scenario.workspace.reload.imaginarium_project_id
  end

  test "saving to Ideas is idempotent and the promoted task has its gallery criteria" do
    key = new_key
    request = source.merge("state" => "ideas", "criteria" => checks)
    task_id = add(request, key: key)
    assert_equal task_id, add(request, key: key)
    assert_equal 1, Task.where(workspace_id: @scenario.workspace_id).count

    call("promote_task", token: @token, key: new_key, ids: { "id" => task_id })
    assert_response :ok
    assert_response_matches_contract
    call("get_task", token: @token, ids: { "id" => task_id })
    assert_response :ok
    assert_response_matches_contract
    page = response.parsed_body
    assert_equal [ @project_id, "backlog", "pocket-to-do", 1 ],
      page.fetch("task").values_at("project_id", "state", "imaginarium_entry_id", "imaginarium_catalog_version")
    assert_equal checks, page.fetch("criteria").map { |criterion| criterion.slice("text", "kind") }
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id)
  end

  test "a newly published entry can become a task and an open sheet keeps its previous revision" do
    initial = ImaginariumCatalog.latest.document
    replacement = initial.fetch("entries").find { |entry| entry["id"] == "pocket-to-do" }.merge(
      "id" => "paper-planner", "title" => "Paper planner", "description" => "A simple local planner.")
    revision = initial.merge("version" => 2, "entries" => [ replacement ])
    ImaginariumCatalog.publish!(revision)

    latest_source = source.merge("title" => replacement.fetch("title"),
      "imaginarium" => { "entry_id" => replacement.fetch("id"), "catalog_version" => 2 })
    new_task = Task.find(add(latest_source))
    old_task = Task.find(add(source))

    assert_equal [ "paper-planner", 2 ], new_task.values_at(:imaginarium_entry_id, :imaginarium_catalog_version)
    assert_equal [ "pocket-to-do", 1 ], old_task.values_at(:imaginarium_entry_id, :imaginarium_catalog_version)
    creation = Event.find_by!(task_id: new_task.id, type: "task.created")
    assert_equal 4, creation.schema_version
    assert_equal "paper-planner", creation.payload.fetch("imaginarium_entry")
    refute creation.payload.key?("catalog_version")
    refute creation.payload.key?("details")

    wrong_revision = latest_source.merge("imaginarium" => source.fetch("imaginarium").merge("catalog_version" => 2))
    call("add_task", token: @token, key: new_key, body: wrong_revision)
    assert_response :unprocessable_entity
    assert_response_matches_contract
    assert_equal 2, Task.where(workspace_id: @scenario.workspace_id).count
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id)
  end

  test "an unpublished catalog version cannot be attached to a task" do
    request = source.merge("imaginarium" => source.fetch("imaginarium").merge("catalog_version" => 999))
    call("add_task", token: @token, key: new_key, body: request)

    assert_response :unprocessable_entity
    assert_response_matches_contract
    assert_equal 0, Task.where(workspace_id: @scenario.workspace_id).count
  end

  test "sending to Ready uses ordinary Add task followed by Complete contract" do
    task_id = add(source)
    assert_equal "backlog", Task.find(task_id).state
    complete(task_id)
    assert_equal [ @project_id, "ready", "pocket-to-do" ], Task.find(task_id).values_at(:project_id, :state, :imaginarium_entry_id)
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id)
  end

  test "a failed Ready check completes the command and leaves its reason on the Backlog task" do
    @scenario.rule(hook: "task.before_ready", checker: "app", checker_function: "minimum_criteria_count",
      parameters: { "minimum_count" => 4 })
    task_id = add(source)
    complete(task_id)
    assert_equal "completed", response.parsed_body.fetch("outcome")
    call("get_task", token: @token, ids: { "id" => task_id })
    assert_response :ok
    assert_response_matches_contract
    assert_equal "backlog", response.parsed_body.dig("task", "state")
    assert_includes response.parsed_body.fetch("holds").pluck("reason"), "contract_incomplete"
    check = response.parsed_body.fetch("rule_checks").find { |row| row["hook"] == "task.before_ready" && row["result"] == "failed" }
    assert check
    assert_predicate check.fetch("reason"), :present?
  end

  # FR-038, the owner's answer of 2026-12-03, "Hold until one connects": a
  # picture prompt sent while no enabled agent has declared an image tool
  # waits in Blocked with a Needs you item, and goes on when one declares it.
  test "FR-038: a picture prompt waits in Blocked until an agent declares an image tool" do
    other = @scenario.seat(role: "builder")
    removed = @scenario.seat(role: "builder")
    builder = @scenario.seat(role: "builder")
    setup = @scenario.workspace.reload.last_seq
    declare(other, [ "mention" ])
    declare(removed, [ "image_tool" ])
    call("remove_seat", token: @token, key: new_key, ids: { "id" => removed.id })
    assert_response :ok
    task_id = add(picture)
    complete(task_id, picture.slice("title", "details"))

    assert_equal "completed", response.parsed_body.fetch("outcome")
    task = Task.find(task_id)
    assert_equal "ready", task.state
    hold = Hold.find_by!(task_id: task_id, reason: "no_image_tool", closed_at: nil)
    item = InboxItem.find_by!(hold_id: hold.id, state: "open")
    assert_equal [ "no_image_tool", %w[open_agents cancel other] ], [ item.kind, item.choices ]
    call("get_board", token: @token)
    assert_response :ok
    assert_response_matches_contract
    card = response.parsed_body.fetch("tasks").find { |row| row.dig("task", "id") == task_id }
    assert_equal [ true, [ "no_image_tool" ] ], card.values_at("blocked", "hold_reasons")

    declare(builder, %w[mention image_tool])
    assert hold.reload.closed_at
    assert_equal "resolved", item.reload.state
    refute Leverage::Holds.held?(task)
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup)
  end

  # An agent that declared an image tool and was then turned off releases
  # nothing; turning it on again does, as does turning on an agent that
  # declared while it was off. Turning on an agent without one does not.
  test "FR-038: turning on an agent that declared an image tool lets a waiting picture prompt go on" do
    earlier = @scenario.seat(role: "builder")
    later = @scenario.seat(role: "builder")
    plain = @scenario.seat(role: "builder")
    setup = @scenario.workspace.reload.last_seq
    declare(earlier, [ "image_tool" ])
    turn(earlier, enabled: false)
    turn(later, enabled: false)
    declare(later, [ "image_tool" ])
    turn(plain, enabled: false)
    first = add(picture)
    complete(first, picture.slice("title", "details"))
    second = add(picture)
    complete(second, picture.slice("title", "details"))
    holds = Hold.where(task_id: [ first, second ], reason: "no_image_tool", closed_at: nil).order(:opened_at).to_a
    assert_equal 2, holds.size, "an agent that is off is not an agent with an image tool"

    turn(plain, enabled: true)
    assert holds.all? { |hold| hold.reload.closed_at.nil? }, "a turned-on agent without an image tool releases nothing"
    turn(earlier, enabled: true)
    assert holds.all? { |hold| hold.reload.closed_at }
    assert_equal %w[resolved resolved], holds.map { |hold| InboxItem.find_by!(hold_id: hold.id).state }

    turn(earlier, enabled: false)
    third = add(picture)
    complete(third, picture.slice("title", "details"))
    hold = Hold.find_by!(task_id: third, reason: "no_image_tool", closed_at: nil)
    turn(later, enabled: true)
    assert hold.reload.closed_at, "an agent that declared while it was off releases the task when it is turned on"
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup)
  end

  test "FR-038: a picture prompt goes straight to Ready when an agent has declared an image tool" do
    general = @scenario.seat(role: "general")
    setup = @scenario.workspace.reload.last_seq
    declare(general, [ "image_tool" ])
    task_id = add(picture)
    complete(task_id, picture.slice("title", "details"))

    assert_equal "ready", Task.find(task_id).state
    assert_empty Hold.where(task_id: task_id)
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup)
  end

  # FR-038, the owner's answer of 2026-12-03 ("Per harness, automatic"): an
  # agent the app runs declares image_tool when its run starts on a harness
  # whose descriptor says it has an image tool, with the same call a
  # self-connected agent makes, so the hold closes through the same path.
  test "FR-038: a run of an app-run agent on a harness with an image tool lets a waiting picture prompt go on" do
    codex = @scenario.credential(provider: "codex")
    assert image_tool_harness?("codex")
    agent = @scenario.seat(role: "builder", credential: codex, model: "")
    setup = @scenario.workspace.reload.last_seq
    task_id = add(picture)
    complete(task_id, picture.slice("title", "details"))
    hold = Hold.find_by!(task_id: task_id, reason: "no_image_tool", closed_at: nil)

    declare(agent, [ "image_tool" ])
    assert hold.reload.closed_at
    refute Leverage::Holds.held?(Task.find(task_id))
    later = add(picture)
    complete(later, picture.slice("title", "details"))
    assert_empty Hold.where(task_id: later), "a new picture prompt is not held while that agent is on"
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup)
  end

  # Change moves the agent to another login; its next run, on the new
  # harness, declares again and replaces the list, so the image tool
  # follows the harness: off on Grok Build, back on with Codex.
  test "FR-038: changing an app-run agent to another harness carries its image tool with the new run" do
    codex = @scenario.credential(provider: "codex")
    grok = @scenario.credential(provider: "grok")
    refute image_tool_harness?("grok")
    agent = @scenario.seat(role: "builder", credential: codex, model: "")
    setup = @scenario.workspace.reload.last_seq
    declare(agent, [ "image_tool" ])

    change_login(agent, grok)
    @scenario.run(agent.reload, on: grok)
    declare(agent, [])
    first = add(picture)
    complete(first, picture.slice("title", "details"))
    hold = Hold.find_by!(task_id: first, reason: "no_image_tool", closed_at: nil)

    change_login(agent, codex)
    @scenario.run(agent.reload, on: codex)
    declare(agent, [ "image_tool" ])
    assert hold.reload.closed_at
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup)
  end

  # Nothing is derived on the server: an agent that connects on its own
  # with a harness's provider, and an app-run agent whose run has not
  # declared yet, have no image tool until a declaration says so.
  test "FR-038: no agent has an image tool until a declaration says so" do
    @scenario.seat(role: "builder", provider: "codex", model: "")
    @scenario.seat(role: "builder", credential: @scenario.credential(provider: "codex"), model: "")
    task_id = add(picture)
    complete(task_id, picture.slice("title", "details"))

    assert Hold.find_by(task_id: task_id, reason: "no_image_tool", closed_at: nil)
    assert_empty SeatCapability.where(workspace_id: @scenario.workspace_id)
  end

  test "FR-038: a prompt that needs no image tool never waits for one" do
    task_id = add(source)
    complete(task_id)

    assert_equal "ready", Task.find(task_id).state
    assert_empty Hold.where(task_id: task_id)
  end

  # FR-038, the owner's answer of 2026-12-03: catalog prompts are written to
  # pass "Every task needs specific details", so the rule does not judge a
  # prompt the owner has not edited. Make it yours fill-ins are not edits.
  test "FR-038: an unedited gallery prompt goes to Ready without the specific-details check" do
    @scenario.with_shipped_rules
    unedited = catalog_prompt("look" => "a chalkboard", "extras" => "a dark mode")
    task_id = add(source.merge(unedited.slice("title", "details")))
    complete(task_id, unedited)

    assert_equal "completed", response.parsed_body.fetch("outcome")
    assert_equal "ready", Task.find(task_id).state
    assert_equal "not_applicable", RuleCheck.find_by!(task_id: task_id, rule_id: specific_details.id).result
    assert_empty Job.where(workspace_id: @scenario.workspace_id, kind: "rule_check")
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id)
  end

  test "FR-038: an edited gallery prompt, title or check, or a blank fill-in, waits for the specific-details check" do
    @scenario.with_shipped_rules
    prompt = catalog_prompt
    edits = [ prompt.merge("details" => "#{prompt.fetch("details")}\n\nMake it purple."),
              prompt.merge("title" => "My to-do"),
              prompt.merge("criteria" => [ { "text" => "It works.", "kind" => "build" }, checks.last ]),
              catalog_prompt("look" => " ") ]
    edits.each do |edited|
      task_id = add(source.merge(edited.slice("title", "details")))
      complete(task_id, edited)

      assert_equal "pending", response.parsed_body.fetch("outcome"), edited.inspect
      assert_equal "backlog", Task.find(task_id).state
      assert_nil RuleCheck.find_by!(task_id: task_id, rule_id: specific_details.id).result
    end
    assert_equal edits.size, Job.where(workspace_id: @scenario.workspace_id, kind: "rule_check").count
  end

  test "a workspace whose Imaginarium project lost its content before deletion was refused gets no gallery task" do
    Project.where(id: @project_id).update_all(name: nil, goal: nil, content_deleted_at: @scenario.database_now)

    call("add_task", token: @token, key: new_key, body: source)

    assert_response :unprocessable_entity
    assert_response_matches_contract
    assert_equal 0, Task.where(workspace_id: @scenario.workspace_id).count
  end

  test "the owner cannot delete the Imaginarium project's content, so the gallery keeps its project" do
    call("delete_project_content", token: @token, key: new_key, ids: { "id" => @project_id })

    assert_response :conflict
    assert_response_matches_contract
    assert_equal %w[refused invalid_state], [ response.parsed_body.fetch("outcome"), response.parsed_body.dig("refusal", "code") ]
    assert_nil Project.find(@project_id).content_deleted_at
    add(source)
  end

  private

  def source
    { "title" => "Pocket to-do", "details" => "Create a checklist that saves locally.",
      "imaginarium" => { "entry_id" => "pocket-to-do", "catalog_version" => 1 } }
  end

  def checks
    [ { "text" => "It opens on the Mac.", "kind" => "build" },
      { "text" => "Tasks are kept.", "kind" => "build" },
      { "text" => "A second agent reviews the work", "kind" => "review" } ]
  end

  def add(body, key: new_key)
    call("add_task", token: @token, key: key, body: body)
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.fetch("result").fetch("task_id")
  end

  # A picture entry of the launch catalog, which needs an image tool.
  def picture
    { "title" => "Storybook pet portrait", "details" => "Paint my corgi as a picture-book hero.",
      "imaginarium" => { "entry_id" => "storybook-pet-portrait", "catalog_version" => 1 } }
  end

  def declare(seat, capabilities)
    call("declare_capabilities", token: @scenario.token_for(seat), key: new_key, body: { "capabilities" => capabilities })
    assert_response :ok
    assert_response_matches_contract
  end

  def change_login(seat, credential)
    call("change_seat", token: @token, key: new_key, ids: { "id" => seat.id }, body: { "credential_id" => credential.id })
    assert_response :ok
    assert_equal "completed", response.parsed_body.fetch("outcome")
  end

  # The has_image_tool fact of the harness that runs the provider's login.
  def image_tool_harness?(provider)
    Leverage::Contract.load("harnesses/#{Leverage::Providers.harness_for(provider)}.json").fetch("has_image_tool")
  end

  def turn(seat, enabled:)
    call("change_seat", token: @token, key: new_key, ids: { "id" => seat.id }, body: { "enabled" => enabled })
    assert_response :ok
    assert_equal "completed", response.parsed_body.fetch("outcome")
  end

  def specific_details = Rule.find_by!(workspace_id: @scenario.workspace_id, key: "specific_details")

  # The catalog's pocket-to-do title, its prompt with the given fill-ins
  # (the defaults otherwise) and its Done when checks, as the gallery sends
  # them.
  def catalog_prompt(fills = {})
    entry = ImaginariumCatalog.find(1).document.fetch("entries").find { |candidate| candidate["id"] == "pocket-to-do" }
    values = entry.fetch("fills").to_h { |fill| [ fill.fetch("key"), fill.fetch("default") ] }.merge(fills)
    { "title" => entry.fetch("title"),
      "details" => entry.fetch("prompt").gsub(/\{(\w+)\}/) { values.fetch(Regexp.last_match(1)) },
      "criteria" => entry.fetch("done_when").map { |text| { "text" => text, "kind" => "build" } } + [ checks.last ] }
  end

  def complete(task_id, edited = {})
    contract = source.slice("title", "details").merge("criteria" => checks, "actions" => [],
      "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => nil).merge(edited)
    call("complete_contract", token: @token, key: new_key, ids: { "id" => task_id }, body: contract)
    assert_includes [ 200, 202 ], response.status, response.body
    assert_response_matches_contract
  end
end
