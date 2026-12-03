require "test_helper"
require_relative "../support/http_calls"
require_relative "../support/hosted_grant_stub"

# Checks of docs/first-public-release.md that the local API can prove with a
# stand-in hosted account service: the first useful action from the
# Imaginarium, sent as the app sends it into the Imaginarium project that
# first sign-in made, survives relaunch, sign-out and a fresh sign-in exactly
# once under the same owner with its work folder; and a same-email account
# with a new UUID (a registration after deletion) cannot take a bound
# workspace, even with the earlier local password.
class FirstReleaseGatesTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls
  include HostedGrantStub

  EXCHANGE = "/v1/owner/hosted_session"
  ID = "6f1d2c8a-3b4e-4a5f-9c7d-0e1f2a3b4c5d"

  setup do
    Session.delete_all
    User.delete_all
    @user = { id: ID, email_address: "owner@example.test", email_verified: true }
  end

  def exchange(local: nil, body: nil)
    headers = { "Idempotency-Key" => SecureRandom.uuid, "Content-Type" => "application/json",
                "Authorization" => "Bearer lwg_#{SecureRandom.urlsafe_base64(32, false)}" }
    headers["X-Leverage-Owner-Session"] = local if local
    post EXCHANGE, params: body&.to_json, headers: headers
  end

  def signed_in
    exchange
    assert_response :ok
    response.parsed_body.dig("result", "session_token")
  end

  def sign_out(token)
    post "/v1/owner/session/sign-out", headers: { "Authorization" => "Bearer #{token}", "Idempotency-Key" => SecureRandom.uuid }
    assert_response :ok
  end

  # The board's cards of the shipped Pocket to-do entry.
  def pocket_cards(token)
    call("get_board", token: token)
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.fetch("tasks").select { |card| card.dig("task", "imaginarium_entry_id") == "pocket-to-do" }
  end

  # The workspace's Imaginarium project, read as the app reads it.
  def imaginarium_project_id(token)
    call("list_projects", token: token)
    assert_response :ok
    assert_response_matches_contract
    projects = response.parsed_body.fetch("projects").select { |project| project["imaginarium"] }
    assert_equal 1, projects.size, "a new workspace has exactly one Imaginarium project"
    projects.sole.fetch("id")
  end

  # The catalog as the Mac's gallery reads it, with the signed-in owner's
  # bearer, and its Pocket to-do entry.
  def served_pocket(token)
    call("get_imaginarium_catalog", token: token)
    assert_response :ok
    assert_response_matches_contract
    catalog = response.parsed_body
    entry = catalog.fetch("entries").find { |candidate| candidate["id"] == "pocket-to-do" }
    assert entry, "the catalog the owner sees offers no Pocket to-do"
    [ catalog.fetch("version"), entry ]
  end

  # A later revision that changes Pocket to-do, so that a send built from the
  # retained first revision would not be the one the owner sees.
  def publish_revised_pocket
    revised = ImaginariumCatalog.latest.document.deep_dup
    revised["version"] += 1
    pocket = revised.fetch("entries").find { |entry| entry.fetch("id") == "pocket-to-do" }
    pocket["title"] = "Pocket to-do, revised"
    pocket["done_when"] = pocket.fetch("done_when") + [ "The list keeps its items after a reload" ]
    ImaginariumCatalog.publish!(revised)
    revised.fetch("version")
  end

  # Pocket to-do as the gallery's Send to Ready sends it (ImaginariumTryModel):
  # Add task in Backlog in the Imaginarium project, then Complete contract
  # with the entry's Done when checks and the task's own folder,
  # `~/Leverage/Imaginarium/<task id>`, as its work reference.
  def pocket_details(entry)
    fills = entry.fetch("fills").to_h { |fill| [ fill.fetch("key"), fill.fetch("default") ] }
    entry.fetch("prompt").gsub(/\{(\w+)\}/) { fills.fetch(Regexp.last_match(1)) }
  end

  def pocket_add(project_id, version, entry)
    { "title" => entry.fetch("title"), "details" => pocket_details(entry), "project_id" => project_id,
      "priority" => "normal", "state" => "backlog",
      "imaginarium" => { "entry_id" => entry.fetch("id"), "catalog_version" => version } }
  end

  def pocket_contract(task_id, entry)
    criteria = entry.fetch("done_when").map { |text| { "text" => text, "kind" => "build" } } +
      [ { "text" => "A second agent reviews the work", "kind" => "review" } ]
    { "title" => entry.fetch("title"), "details" => pocket_details(entry), "criteria" => criteria, "actions" => [],
      "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => "~/Leverage/Imaginarium/#{task_id}" }
  end

  def work_reference(token, task_id)
    call("get_task", token: token, ids: { "id" => task_id })
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.dig("task", "work_reference")
  end

  test "the shipped catalog offers Pocket to-do, the entry the first useful action names" do
    shipped = JSON.parse(File.read(Rails.root.join("db/imaginarium_catalog.json")))
    entry = shipped.fetch("entries").find { |candidate| candidate["id"] == "pocket-to-do" }
    assert entry, "the launch catalog has no pocket-to-do entry"
    assert_equal "Pocket to-do", entry.fetch("title")
    assert_predicate entry.fetch("done_when"), :present?
    served = ImaginariumCatalog.find_by!(version: shipped.fetch("version")).document.fetch("entries").pluck("id")
    assert_includes served, "pocket-to-do"
  end

  test "Pocket to-do sent to Ready is on the board once after a retried send, relaunch, sign-out and sign-in" do
    published = publish_revised_pocket
    with_hosted do
      token = signed_in
      workspace_id = User.sole.workspace_id
      project_id = imaginarium_project_id(token)
      version, entry = served_pocket(token)
      assert_equal published, version, "the owner sees the latest published revision"

      # Send to Ready: Add task, retried with its key as after a lost reply, then Complete contract.
      add_key = SecureRandom.uuid
      2.times do
        call("add_task", token: token, key: add_key, body: pocket_add(project_id, version, entry))
        assert_response :ok
      end
      task_id = response.parsed_body.dig("result", "task_id")
      reference = "~/Leverage/Imaginarium/#{task_id}"
      complete_key = SecureRandom.uuid
      2.times do
        call("complete_contract", token: token, key: complete_key, ids: { "id" => task_id }, body: pocket_contract(task_id, entry))
        assert_includes [ 200, 202 ], response.status, response.body
      end
      assert_equal [ [ task_id, "ready" ] ], pocket_cards(token).map { |card| card.fetch("task").values_at("id", "state") }
      assert_equal reference, work_reference(token, task_id)

      # Relaunch: the Mac renews its local bearer with a fresh grant.
      exchange(local: token)
      assert_response :ok
      assert_equal token, response.parsed_body.dig("result", "session_token")
      assert_equal [ task_id ], pocket_cards(token).map { |card| card.dig("task", "id") }

      # Sign-out locks the board; the same account's next sign-in reopens it.
      sign_out(token)
      get "/v1/owner/board", headers: { "Authorization" => "Bearer #{token}" }
      assert_response :unauthorized
      again = signed_in
      refute_equal token, again
      assert_equal [ [ task_id, "ready" ] ], pocket_cards(again).map { |card| card.fetch("task").values_at("id", "state") }
      assert_equal reference, work_reference(again, task_id)
      assert_equal [ project_id, "pocket-to-do", version, "Pocket to-do, revised" ],
                   Task.find(task_id).attributes.values_at("project_id", "imaginarium_entry_id",
                                                           "imaginarium_catalog_version", "title")
      assert_equal [ ID, workspace_id ], User.sole.values_at(:hosted_account_id, :workspace_id)
      assert_equal 1, Task.where(workspace_id: workspace_id).count
      assert_empty Leverage::Replay.diff(workspace_id)
      assert_empty Leverage::LogAudit.call(workspace_id)
    end
  end

  test "the earlier local password cannot move a bound workspace to a same-email account with a new UUID" do
    scenario = Scenario.new
    owner = scenario.owner(email_address: @user.fetch(:email_address))
    proof = { local_password: Scenario::PASSWORD }
    with_hosted do
      exchange(body: proof)
      assert_response :ok
    end
    assert_equal ID, owner.reload.hosted_account_id
    sessions = Session.count

    @user = @user.merge(id: SecureRandom.uuid)
    with_hosted do
      exchange(body: proof)
      assert_response :forbidden
      assert_response_matches_contract
      assert_equal "account_mismatch", response.parsed_body.dig("error", "code")
      exchange
      assert_response :forbidden
      assert_equal "account_mismatch", response.parsed_body.dig("error", "code")
    end
    assert_equal [ ID, scenario.workspace_id ], owner.reload.values_at(:hosted_account_id, :workspace_id)
    assert_equal 1, Event.where(workspace_id: scenario.workspace_id, type: "workspace.hosted_account_bound").count
    assert_equal sessions, Session.count
  end
end
