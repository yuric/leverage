require "test_helper"

# Checks of docs/first-public-release.md that the account service proves on
# its own: a verification link works once, and nothing about an address that
# is not verified (a request from that address, or a session issued before
# the address stopped being verified, or a grant issued before then) can
# delete an account or grant workspace access.
class FirstReleaseGatesTest < ActionDispatch::IntegrationTest
  EMAIL = "first-release@example.test"
  PASSWORD = "a long example passphrase"

  def bearer(token)
    { "Authorization" => "Bearer #{token}", "Accept" => "application/json" }
  end

  def delete_natively(token)
    post "/account_deletion", params: { account_deletion: { password: PASSWORD, confirmation: "delete" } }, as: :json,
      headers: bearer(token)
  end

  test "a verification link used a second time is refused and leaves the one account as it was" do
    post "/registration", params: { registration: { email_address: EMAIL, password: PASSWORD } }, as: :json
    assert_response :accepted
    url = next_mail_link
    token = Rack::Utils.parse_query(url.query).fetch("token")
    submit_form url.request_uri, "/verification", verification: { token: token, password: PASSWORD }
    assert_redirected_to "/session/new"
    verified = User.sole.verified_at
    assert verified

    submit_form url.request_uri, "/verification", verification: { token: token, password: PASSWORD }
    assert_response :unprocessable_entity
    post "/verification", params: { verification: { token: token, password: PASSWORD } }, as: :json
    assert_response :unprocessable_entity
    assert_equal [ verified ], User.pluck(:verified_at)
    assert_empty UserSession.all
  end

  test "an address that is not verified cannot sign in, delete the account or get a workspace grant" do
    post "/registration", params: { registration: { email_address: EMAIL, password: PASSWORD } }, as: :json
    assert_response :accepted
    unverified = User.sole
    assert_nil unverified.verified_at

    post "/session", params: { session: { email_address: EMAIL, password: PASSWORD } }, as: :json
    assert_response :unauthorized
    post "/account_deletion", params: { account_deletion: { password: PASSWORD, confirmation: "delete" } }, as: :json
    assert_response :unauthorized
    assert User.exists?(unverified.id)

    # A session issued while verified stops working once the address is not.
    unverified.update!(verified_at: Time.current)
    native = UserSession.issue(unverified, "native")
    unverified.update!(verified_at: nil)
    delete_natively(native)
    assert_response :unauthorized
    post "/workspace_grants", headers: { "Authorization" => "Bearer #{native}" }
    assert_response :unauthorized
    assert User.exists?(unverified.id)
    assert_empty WorkspaceGrant.all
  end

  test "a workspace grant issued while verified cannot be redeemed once the address is no longer verified" do
    user = User.create!(email_address: EMAIL, password: PASSWORD, verified_at: Time.current)
    native = UserSession.issue(user, "native")
    post "/workspace_grants", headers: { "Authorization" => "Bearer #{native}" }
    assert_response :success
    grant = response.parsed_body.fetch("grant")

    user.update!(verified_at: nil)
    post "/workspace_grants/redeem", headers: { "Authorization" => "Bearer #{grant}", "Accept" => "application/json" }
    assert_response :unauthorized
    refute_includes response.body, user.id
  end
end
