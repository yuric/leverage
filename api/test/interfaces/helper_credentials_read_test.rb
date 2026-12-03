require "test_helper"

# GET /v1/helper/credentials (list_helper_credentials): the helper's
# start-up read of which credentials its workspace holds, so that it can
# delete a Keychain item or accounts folder of that workspace the server
# does not list (the owner's answer of 2026-12-03, "Yes, with guards").
# It answers ids only, every row of the workspace, an Add still running
# included, so the helper never deletes what a running Add saved.
class HelperCredentialsReadTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions

  PATH = "/v1/helper/credentials".freeze

  setup do
    @scenario = Scenario.new
    @token = @scenario.helper_token
  end

  def get_as(token: @token)
    headers = {}
    headers["Authorization"] = "Bearer #{token}" if token
    get PATH, headers: headers
  end

  test "answers the workspace's id and every credential id it holds, an Add still running included" do
    added = @scenario.credential
    token = @scenario.token_credential(provider: "openrouter")
    adding = @scenario.credential(provider: "codex", added: false)
    Scenario.new.credential

    get_as

    assert_response :ok
    assert_response_matches_contract
    body = response.parsed_body
    assert_equal @scenario.workspace_id, body["workspace_id"]
    assert_equal [ added.id, token.id, adding.id ].sort, body["credential_ids"]
  end

  test "answers an empty list when the workspace holds no credential" do
    Scenario.new.credential

    get_as

    assert_response :ok
    assert_response_matches_contract
    assert_equal({ "workspace_id" => @scenario.workspace_id, "credential_ids" => [] }, response.parsed_body)
  end

  test "explicit discarded login ids reach only their workspace helper, even when no credential remains" do
    id = SecureRandom.uuid
    HelperRequest.create!(workspace_id: @scenario.workspace_id, kind: "run_add_checks", state: "failed",
      requested_at: Time.current, finished_at: Time.current, credential_id: id,
      params: { "provider" => "codex", "credential_kind" => "login" })
    other = Scenario.new
    HelperRequest.create!(workspace_id: other.workspace_id, kind: "run_add_checks", state: "failed",
      requested_at: Time.current, finished_at: Time.current, credential_id: SecureRandom.uuid,
      params: { "provider" => "codex", "credential_kind" => "login" })
    get_as
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ id ], response.parsed_body.fetch("discarded_login_ids")
    assert_empty response.parsed_body.fetch("credential_ids")
  end

  test "is 401 with no token, a seat's token or an owner's token" do
    [ nil, @scenario.token_for(@scenario.seat(role: "builder")), @scenario.owner_token ].each do |token|
      get_as(token: token)

      assert_response :unauthorized
      assert_equal "unauthenticated", response.parsed_body.dig("error", "code")
    end
  end

  test "writes no event and no commands row" do
    @scenario.credential
    before = [ Event.count, Command.count ]

    get_as

    assert_equal before, [ Event.count, Command.count ]
  end
end
