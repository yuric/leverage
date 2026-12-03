require "test_helper"
require_relative "../support/http_calls"
require_relative "../support/hosted_grant_stub"

# Checks of docs/first-public-release.md that the local API can prove with a
# stand-in hosted account service: the first useful action from the
# Imaginarium survives relaunch, sign-out and a fresh sign-in exactly once
# under the same owner, and a same-email registration after deletion (a new
# account UUID) cannot open the workspace.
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

  # The catalog's own Pocket to-do, as the gallery's Send to Ready sends it:
  # Add task, then Complete contract with the entry's Done when checks.
  def pocket_to_do
    entry = ImaginariumCatalog.find(1).document.fetch("entries").find { |candidate| candidate["id"] == "pocket-to-do" }
    fills = entry.fetch("fills").to_h { |fill| [ fill.fetch("key"), fill.fetch("default") ] }
    details = entry.fetch("prompt").gsub(/\{(\w+)\}/) { fills.fetch(Regexp.last_match(1)) }
    criteria = entry.fetch("done_when").map { |text| { "text" => text, "kind" => "build" } } +
      [ { "text" => "A second agent reviews the work", "kind" => "review" } ]
    [ { "title" => entry.fetch("title"), "details" => details,
        "imaginarium" => { "entry_id" => "pocket-to-do", "catalog_version" => 1 } },
      { "title" => entry.fetch("title"), "details" => details, "criteria" => criteria, "actions" => [],
        "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => nil } ]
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
    with_hosted do
      token = signed_in
      workspace = Workspace.find(User.sole.workspace_id)
      Leverage::Timers.apply_workspace(workspace, "install_imaginarium_project", at: Time.current)
      add, contract = pocket_to_do

      # Send to Ready: Add task, retried with its key as after a lost reply, then Complete contract.
      add_key = SecureRandom.uuid
      2.times do
        call("add_task", token: token, key: add_key, body: add)
        assert_response :ok
      end
      task_id = response.parsed_body.dig("result", "task_id")
      complete_key = SecureRandom.uuid
      2.times do
        call("complete_contract", token: token, key: complete_key, ids: { "id" => task_id }, body: contract)
        assert_includes [ 200, 202 ], response.status, response.body
      end
      assert_equal [ [ task_id, "ready" ] ], pocket_cards(token).map { |card| card.fetch("task").values_at("id", "state") }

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
      assert_equal [ ID, workspace.id ], User.sole.values_at(:hosted_account_id, :workspace_id)
      assert_equal 1, Task.where(workspace_id: workspace.id).count
      assert_empty Leverage::Replay.diff(workspace.id)
      assert_empty Leverage::LogAudit.call(workspace.id)
    end
  end

  test "a same-email registration after deletion is a new account UUID and cannot open or adopt the workspace" do
    with_hosted { signed_in }
    owner = User.sole
    sessions = Session.count
    @user = @user.merge(id: SecureRandom.uuid)
    with_hosted do
      exchange
      assert_response :forbidden
      assert_response_matches_contract
      exchange(body: { local_password: Scenario::PASSWORD })
      assert_response :forbidden
    end
    assert_equal [ ID, owner.workspace_id ], User.sole.values_at(:hosted_account_id, :workspace_id)
    assert_equal sessions, Session.count
  end
end
