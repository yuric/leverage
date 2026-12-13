require "test_helper"
require_relative "../support/http_calls"

# Export workspace (FR-085): the owner reads a portable, readable copy of
# the projects and tasks. It holds the content a person wrote and no
# secret, and content the owner deleted is not in it.
class WorkspaceExportTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  # Keys that would name a secret or a sign-in. The export has none, at any
  # depth.
  SECRET_KEY = /token|password|digest|session|credential|keychain|secret|helper|account_email/i
  # What a Leverage token or a bearer header looks like (scripts/secret_scan.py).
  TOKEN_SHAPE = /lv[sho]_[A-Za-z0-9_-]{16,}/
  BEARER_SHAPE = /bearer\s+\S{16,}/i

  setup do
    @scenario = Scenario.new
    @owner_token = @scenario.owner_token
    @credential = @scenario.credential(account_email: "made-up-login@example.test")
    @builder = @scenario.seat(role: "builder", name: "Made-up builder", credential: @credential)
    @reviewer = @scenario.seat(role: "reviewer", name: "Made-up reviewer")
    @helper_token = @scenario.helper_token
    @project = @scenario.project(name: "Made-up garden", brief: [ { kind: "rule", text: "Keep made-up pages plain." } ])
    @task = @scenario.task(state: "done", project: @project, builder: @builder, reviewer: @reviewer,
      title: "Plant made-up seeds", details: "Sow the made-up seeds in rows.", work_reference: "~/work/made-up-garden")
    criterion = Criterion.find_by!(task_id: @task.id, kind: "build")
    Evidence.create!(workspace_id: @scenario.workspace_id, criterion_id: criterion.id, kind: "note",
      value: "Made-up rows are sown.", attached_by_seat_id: @builder.id)
    Review.where(task_id: @task.id).update_all(handoff_note: "Made-up handoff: seeds are in.", notes: "Made-up review notes.")
    @scenario.question(@task, outcome: "answered", answerer: @scenario.owner,
      text: "Which made-up row first?", answer: "The made-up north row.", asking_seat: @builder)
    call("add_task_comment", token: @owner_token, key: new_key, ids: { "id" => @task.id },
      body: { "text" => "A made-up owner comment." })
    assert_response :success
  end

  test "only a signed-in owner session reads the export" do
    [ nil, @helper_token, @scenario.token_for(@builder), "lvo_made-up-not-a-session-token" ].each do |token|
      call("get_workspace_export", token: token)

      assert_response :unauthorized
      assert_response_matches_contract
    end
  end

  test "the owner alone sets the build commands that are retained in the export" do
    saved = ENV[Leverage::BuildCommands::SWITCH]
    ENV[Leverage::BuildCommands::SWITCH] = nil
    ids = { "id" => @project.id }
    operation = "set_project_build_commands"
    body = { "build_commands" => [ "swift test", "make check" ] }
    call(operation, token: @owner_token, ids: ids, key: new_key, body: body)
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    ENV[Leverage::BuildCommands::SWITCH] = "true"
    call(operation, token: @scenario.token_for(@builder), ids: ids, key: new_key, body: body)
    assert_response :unauthorized
    call(operation, token: @owner_token, ids: ids, key: new_key, body: { "build_commands" => [ "make", "git push" ] })
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "invalid_build_commands", response.parsed_body.dig("refusal", "code")
    call(operation, token: @owner_token, ids: ids, key: new_key, body: body)
    assert_response :ok
    assert_response_matches_contract
    call("list_projects", token: @owner_token)
    assert_response_matches_contract
    assert_equal body.fetch("build_commands"), response.parsed_body.fetch("projects").sole.fetch("build_commands")
    ENV[Leverage::BuildCommands::SWITCH] = nil
    call("list_projects", token: @owner_token)
    assert_response_matches_contract
    refute response.parsed_body.fetch("projects").sole.key?("build_commands")
    assert_equal body.fetch("build_commands"), read_export.fetch("projects").sole.fetch("build_commands")
  ensure
    ENV[Leverage::BuildCommands::SWITCH] = saved
  end

  test "the export holds the readable projects, task descriptions and results" do
    export = read_export

    assert_equal [ "leverage-workspace-export", 3 ], export.values_at("format", "format_version")
    project = export.fetch("projects").find { |row| row.fetch("id") == @project.id }
    assert_equal "Made-up garden", project.fetch("name")
    assert_equal [ { "kind" => "rule", "text" => "Keep made-up pages plain." } ], project.fetch("brief")

    task = export.fetch("tasks").sole
    assert_equal [ @project.id, "Plant made-up seeds", "Sow the made-up seeds in rows.", "~/work/made-up-garden", "done" ],
      task.values_at("project_id", "title", "details", "work_reference", "state")
    build = task.fetch("criteria").find { |row| row.fetch("kind") == "build" }
    assert_equal "passed", build.fetch("state")
    assert_equal [ "Made-up rows are sown." ], build.fetch("evidence").map { |row| row.fetch("value") }
    review = task.fetch("reviews").sole
    assert_equal [ "Made-up handoff: seeds are in.", "Made-up reviewer", "passed", "Made-up review notes." ],
      review.values_at("handoff_note", "reviewer", "verdict", "notes")
    question = task.fetch("questions").sole
    assert_equal [ "Which made-up row first?", "The made-up north row.", "Made-up builder" ],
      question.values_at("text", "answer", "asked_by")
    assert_equal [ [ "owner", "Owner", "A made-up owner comment." ] ],
      task.fetch("comments").map { |row| row.values_at("author_kind", "author", "text") }
    timeline = task.fetch("timeline")
    assert_equal Event.where(task_id: @task.id).order(:seq).pluck(:type), timeline.map { |row| row.fetch("type") }
    assert_includes timeline.map { |row| row.fetch("actor") }, "Made-up builder"
    assert_equal [ 0, 0 ], export.values_at("deleted_projects", "deleted_tasks")
  end

  test "directing fields export retained chat, active labels, saved views and each task's delegate and tags" do
    scope = { workspace_id: @scenario.workspace_id }
    label = Label.create!(**scope, name: "Orchard", colour: "green")
    removed = Label.create!(**scope, name: "Old orchard colour", colour: "grey", removed_at: Time.current)
    silent = @scenario.seat(role: "builder", name: "Silent view agent")
    unlisted = Scenario.new.seat(role: "builder", name: "A seat in another workspace")
    TaskLabel.create!(**scope, task_id: @task.id, label_id: label.id)
    view = SavedView.create!(**scope, name: "Orchard work", position: 4, layout: "list", grouping: "label",
      sorting: "spend", filters: { "label_ids" => [ label.id, removed.id ], "agent_ids" => [ silent.id, unlisted.id ],
        "delegate_seat_ids" => [ nil, silent.id ] })
    @task.update!(delegate_seat_id: @builder.id)
    tag = TaskTag.create!(**scope, task_id: @task.id, kind: "warning", statement: "Check the orchard", added_at: Time.current,
      added_by_kind: "owner")
    chat = ChatMessage.create!(**scope, author_kind: "seat", author_seat_id: @builder.id, task_id: @task.id,
      text: "Keep this orchard message", created_at: Time.current)
    erased = ChatMessage.create!(**scope, author_kind: "owner", created_at: Time.current, deleted_at: Time.current)
    foreign = Scenario.new
    ChatMessage.create!(workspace_id: foreign.workspace_id, author_kind: "owner", text: "Elsewhere", created_at: Time.current)

    export = read_export
    assert_equal [ { "id" => label.id, "name" => label.name, "colour" => label.colour } ], export.fetch("labels")
    exported_view = export.fetch("views").find { |entry| entry.fetch("id") == view.id }
    assert_equal view.filters, exported_view.fetch("filters")
    assert_equal [ removed.id ], exported_view.fetch("missing_label_ids")
    assert_equal [ { "id" => silent.id, "name" => silent.name } ], exported_view.fetch("filter_agents")
    refute_includes JSON.generate(export), unlisted.name
    assert_equal [ [ chat.id, @builder.name, chat.text, @task.id ] ],
      export.fetch("chat").map { |entry| entry.values_at("id", "author_name", "text", "task_id") }
    task = export.fetch("tasks").sole
    assert_equal [ @builder.id, [ label.id ] ], task.values_at("delegate_seat_id", "label_ids")
    assert_equal [ tag.id, tag.statement ], task.fetch("tags").sole.values_at("id", "statement")
    refute_includes JSON.generate(export), erased.id
    refute_includes JSON.generate(export), "Old orchard colour"
  end

  test "a silent delegate on a terminal task retains its name after seat removal and content erasure" do
    silent = @scenario.seat(role: "builder", name: "Silent orchard delegate")
    @task.update!(delegate_seat_id: silent.id)
    gone = @scenario.task(state: "cancelled")
    gone.update!(delegate_seat_id: silent.id)
    assert_empty ChatMessage.where(workspace_id: @scenario.workspace_id, author_seat_id: silent.id)
    assert_equal silent.name, read_export.fetch("tasks").find { |row| row["id"] == @task.id }.fetch("delegate_name")
    call("remove_seat", token: @owner_token, key: new_key, ids: { "id" => silent.id })
    assert_response :success
    delete_content("delete_task_content", gone)
    assert_equal silent.id, gone.reload.delegate_seat_id
    assert_equal [ silent.id, silent.name ], read_export.fetch("tasks").sole.values_at("delegate_seat_id", "delegate_name")
  end

  test "a task left to Any agent exports a null delegate ID and name" do
    assert_nil @task.reload.delegate_seat_id
    row = read_export.fetch("tasks").find { |entry| entry["id"] == @task.id }
    assert_equal [ nil, nil ], row.values_at("delegate_seat_id", "delegate_name")
    assert row.key?("delegate_seat_id") && row.key?("delegate_name")
  end

  # The live and removed cases, with real starts and a receipt, are in
  # test/engine/hosted_apps_test.rb. Here: the wire shape, and an address
  # no accepted receipt made live is not exported.
  test "every outward action carries app_address and grant_id, null unless a deploy has them, and no secret" do
    scope = { workspace_id: @scenario.workspace_id, task_id: @task.id }
    deploy = Action.create!(**scope, position: 1, kind: "deploy", description: "Deploy the made-up garden app.",
      state: "done", image_digest: "a" * 64, grant_id: "grant_abcdefghijklmnopqrstuvwxyz",
      app_address: "https://made-up-garden-7k2q.apps.example")
    unreached = Action.create!(**scope, position: 2, kind: "deploy", description: "A made-up deploy not started.",
      state: "contracted")
    publish = Action.create!(**scope, position: 3, kind: "publish", description: "Publish the made-up page.",
      state: "contracted")

    actions = read_export.fetch("tasks").sole.fetch("actions")

    assert_equal [ deploy.position, unreached.position, publish.position ], actions.map { |row| row.fetch("position") }
    assert_equal [ nil, "grant_abcdefghijklmnopqrstuvwxyz" ], actions[0].values_at("app_address", "grant_id"),
      "no receipt made the app live"
    [ actions[1], actions[2] ].each do |row|
      assert row.key?("app_address") && row.key?("grant_id")
      assert_equal [ nil, nil ], row.values_at("app_address", "grant_id")
    end
    text = JSON.generate(actions)
    refute_includes text, deploy.image_digest
    refute_match TOKEN_SHAPE, text
    refute_match BEARER_SHAPE, text
    keys = []
    collect_keys(actions, keys)
    assert_equal %w[app_address description grant_id kind position state], keys.uniq.sort
  end

  test "the export carries no token, session, credential or other secret" do
    text = JSON.generate(read_export)

    secrets = [ Scenario::PASSWORD, @owner_token, @helper_token, @scenario.token_for(@builder),
      @scenario.token_for(@reviewer), "made-up-login@example.test", @credential.id, @credential.name,
      *User.where(workspace_id: @scenario.workspace_id).pluck(:password_digest),
      *Session.where(workspace_id: @scenario.workspace_id).pluck(:token_hash),
      *Seat.where(workspace_id: @scenario.workspace_id).pluck(:token_hash),
      *Helper.where(workspace_id: @scenario.workspace_id).pluck(:token_hash) ].compact
    assert_operator secrets.size, :>=, 10
    secrets.each { |secret| refute_includes text, secret }
    refute_match TOKEN_SHAPE, text
    refute_match BEARER_SHAPE, text
    keys = []
    collect_keys(JSON.parse(text), keys)
    assert_empty keys.uniq.grep(SECRET_KEY)
  end

  test "deleted content is left out and only counted" do
    gone = @scenario.project(name: "Made-up deleted project", brief: [ { kind: "rule", text: "Made-up deleted brief." } ])
    @scenario.task(state: "cancelled", project: gone, title: "Made-up deleted task", details: "Made-up deleted details.")
    other = @scenario.task(state: "cancelled", title: "Made-up other deleted task", work_reference: "~/work/made-up-gone")
    call("add_task_comment", token: @owner_token, key: new_key, ids: { "id" => other.id },
      body: { "text" => "Made-up deleted comment." })
    assert_response :success
    delete_content("delete_task_content", other)
    delete_content("delete_project_content", gone)

    export = read_export

    assert_equal [ 1, 2 ], export.values_at("deleted_projects", "deleted_tasks")
    assert_equal [ @project.id ], export.fetch("projects").map { |row| row.fetch("id") } - [ imaginarium_project_id ].compact
    assert_equal [ @task.id ], export.fetch("tasks").map { |row| row.fetch("id") }
    text = JSON.generate(export)
    [ "Made-up deleted", "made-up-gone", gone.id, other.id ].each { |word| refute_includes text, word }
  end

  private

  def read_export
    call("get_workspace_export", token: @owner_token)
    assert_response :ok
    assert_response_matches_contract
    assert_includes response.headers["Cache-Control"], "no-store"
    response.parsed_body
  end

  def delete_content(operation, record)
    call(operation, token: @owner_token, key: new_key, ids: { "id" => record.id })
    assert_response :success
    assert_equal "completed", response.parsed_body.fetch("outcome"), response.body
  end

  def imaginarium_project_id = @scenario.workspace.reload.imaginarium_project_id

  def collect_keys(value, keys)
    case value
    when Hash then value.each { |key, inner| keys << key; collect_keys(inner, keys) }
    when Array then value.each { |inner| collect_keys(inner, keys) }
    end
  end
end
