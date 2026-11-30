require "test_helper"

class WorkspaceGrantsTest < ActionDispatch::IntegrationTest
  setup do
    @user = User.create!(email_address: "grant-owner@example.test", password: "example secure passphrase", verified_at: Time.current)
    @token = UserSession.issue(@user, "native")
  end

  def issue
    post "/workspace_grants", headers: { "Authorization" => "Bearer #{@token}" }
    assert_response :created
    assert_nil response.get_header("Set-Cookie")
    response.parsed_body.fetch("grant")
  end

  def redeem(grant)
    post "/workspace_grants/redeem", headers: { "Authorization" => "Bearer #{grant}" }
  end

  test "a workspace grant proves the issuer identity exactly once and has no other authority" do
    grant = issue
    assert_match(/\Alwg_[A-Za-z0-9_-]{43}\z/, grant)
    refute_equal grant, WorkspaceGrant.sole.token_digest
    get "/session", headers: { "Authorization" => "Bearer #{grant}" }
    assert_response :unauthorized
    post "/workspace_grants", headers: { "Authorization" => "Bearer #{grant}" }
    assert_response :unauthorized
    redeem(@token)
    assert_response :unauthorized
    redeem(grant)
    assert_response :success
    assert_equal @user.public_identity.stringify_keys, response.parsed_body.fetch("user")
    assert_nil response.get_header("Set-Cookie")
    redeem(grant)
    assert_response :unauthorized
  end

  test "a grant expires at sixty seconds and requires a currently usable native session" do
    freeze_time
    grant = issue
    travel 60.seconds
    redeem(grant)
    assert_response :unauthorized
    grant = issue
    @user.update!(disabled_at: Time.current)
    redeem(grant)
    assert_response :unauthorized
    @user.update!(disabled_at: nil)
    grant = issue
    UserSession.lookup(@token, "native").update!(expires_at: Time.current)
    redeem(grant)
    assert_response :unauthorized
    @token = UserSession.issue(@user, "native")
    grant = issue
    delete "/session", headers: { "Authorization" => "Bearer #{@token}" }
    redeem(grant)
    assert_response :unauthorized
  end

  test "browser cookies and browser session credentials cannot issue or redeem grants" do
    browser = UserSession.issue(@user, "browser")
    submit_form "/session/new", "/session", session: { email_address: @user.email_address, password: "example secure passphrase" }
    assert_redirected_to "/account"
    post "/workspace_grants"
    assert_response :unauthorized
    post "/workspace_grants", headers: { "Authorization" => "Bearer #{browser}" }
    assert_response :unauthorized
    post "/workspace_grants/redeem"
    assert_response :unauthorized
  end
end
