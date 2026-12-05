require_relative "test_helper"
require_relative "../lib/hosting/aws/registry"

# What a push grant lets the Mac do, and what it does not (FR-177, HA-7,
# HA-8; docs/beta-setup/PRD.md item 1): the registry credentials reach the
# grant's own repository only, a deploy runs only the grant's digest, and
# an image of that digest in another app's repository under the same
# registry deploys nothing.
class PushGrantScopeTest < Minitest::Test
  APP = "aaaaaaaaaaaa".freeze
  OTHER_APP = "bbbbbbbbbbbb".freeze
  UPLOADS = %w[ecr:InitiateLayerUpload ecr:UploadLayerPart ecr:CompleteLayerUpload ecr:PutImage].freeze

  def setup
    @w = World.new
  end

  def refusal(response)
    status, body = response
    [body.dig("error", "code"), status]
  end

  # The session policy the grant's credentials are made under, as the real
  # adapter sends it to STS (stubbed: nothing reaches AWS).
  def session_policy(app_id)
    sts = Aws::STS::Client.new(stub_responses: true, region: "us-east-1")
    sts.stub_responses(:assume_role, { credentials: { access_key_id: "ASIAEXAMPLE", secret_access_key: "made-up",
                                                      session_token: "made-up", expiration: Time.utc(2026, 12, 1, 10, 15) } })
    ecr = Aws::ECR::Client.new(stub_responses: true, region: "us-east-1")
    ecr.stub_responses(:get_authorization_token, { authorization_data: [{ authorization_token: ["AWS:made-up-token"].pack("m0"),
                                                                          expires_at: Time.utc(2026, 12, 1, 22) }] })
    registry = Hosting::AwsAdapters::Registry.new(client: ecr, sts: sts, account_id: "123456789012", region: "us-east-1",
                                                  push_role_arn: "arn:aws:iam::123456789012:role/leverage-hosting-push",
                                                  ecr_for_credentials: ->(_session) { ecr })
    registry.push_credentials(app_id, 900)
    assume = sts.api_requests.sole[:params]
    assert_equal "arn:aws:iam::123456789012:role/leverage-hosting-push", assume[:role_arn]
    JSON.parse(assume[:policy])
  end

  def repository_arn(name) = "arn:aws:ecr:us-east-1:123456789012:repository/#{name}"

  # Whether an Allow statement of the policy names the action on the
  # resource. The policy uses no wildcard in an action and no wildcard in a
  # resource other than "*" (asserted below), so exact matching is IAM's
  # own matching for it. A session policy can only narrow the role's.
  def allows?(policy, action, resource)
    policy["Statement"].any? do |statement|
      statement["Effect"] == "Allow" && Array(statement["Action"]).include?(action) &&
        Array(statement["Resource"]).any? { |named| named == "*" || named == resource }
    end
  end

  def test_the_grants_credentials_may_upload_to_its_own_repository_and_no_other
    policy = session_policy(APP)
    statements = policy["Statement"]
    statements.each do |statement|
      assert_equal %w[Action Effect Resource], statement.keys.sort - %w[Sid], "no NotAction, NotResource or Condition"
      assert_equal "Allow", statement["Effect"]
      Array(statement["Action"]).each { |action| refute_includes action, "*", "no wildcard action" }
      Array(statement["Resource"]).each do |resource|
        next if resource == "*"

        refute_includes resource, "*", "no wildcard repository"
      end
    end
    # Only the registry login is allowed on every resource, and it uploads nothing.
    assert_equal [["ecr:GetAuthorizationToken"]], statements.select { |s| Array(s["Resource"]).include?("*") }.map { |s| Array(s["Action"]) }

    own = repository_arn("apps/#{APP}")
    others = [repository_arn("apps/#{OTHER_APP}"), repository_arn("apps/#{APP}x"), repository_arn("apps"),
              repository_arn("#{APP}"), repository_arn("other/#{APP}"),
              "arn:aws:ecr:us-east-1:210987654321:repository/apps/#{APP}",
              "arn:aws:ecr:eu-west-1:123456789012:repository/apps/#{APP}"]
    Hosting::AwsAdapters::Registry::PUSH_ACTIONS.each do |action|
      assert allows?(policy, action, own), "#{action} on the grant's repository"
      others.each { |other| refute allows?(policy, action, other), "#{action} on #{other}" }
    end
    # A second app's grant reaches the second app's repository only.
    second = session_policy(OTHER_APP)
    UPLOADS.each do |action|
      assert allows?(second, action, repository_arn("apps/#{OTHER_APP}"))
      refute allows?(second, action, own), "the second grant cannot upload to the first app's repository"
    end
  end

  # Two tasks of the same account under the same registry: each grant names
  # its own repository and credentials made for that repository alone; the
  # approved digest pushed to the other app's repository deploys nothing
  # under this grant, and another digest pushed to this app's repository is
  # refused.
  def test_a_deploy_takes_only_the_grants_digest_from_the_grants_own_repository
    other_task = "00000000-0000-4000-8000-000000000402"
    other_action = "00000000-0000-4000-8000-000000000401"
    @w.accounts.limits[World::ACCOUNT] = 2
    status, grant = @w.grant
    assert_equal 201, status
    status, other = @w.grant(task: other_task, action: other_action)
    assert_equal 201, status
    app_id = grant["app"]["app_id"]
    other_id = other["app"]["app_id"]
    refute_equal app_id, other_id
    assert_equal grant["registry"], other["registry"], "one registry"
    assert_equal ["#{grant["registry"]}/apps/#{app_id}", "#{grant["registry"]}/apps/#{other_id}"],
                 [grant["repository"], other["repository"]]
    assert_equal [[:push_credentials, app_id, 900], [:push_credentials, other_id, 900]],
                 @w.journal.select { |entry| entry.first == :push_credentials }

    start = ->(digest) { @w.call("POST", "/v1/deploys", { "grant_id" => grant["grant_id"], "image_digest" => digest }) }
    @w.registry.push(other_id, World::DIGEST)
    assert_equal ["image_not_found", 409], refusal(start.call(World::DIGEST)),
                 "the approved digest in another app's repository is not this grant's image"
    @w.registry.push(app_id, World::OTHER_DIGEST)
    assert_equal ["digest_mismatch", 409], refusal(start.call(World::OTHER_DIGEST)),
                 "another digest in the grant's own repository is refused"
    assert_equal ["image_not_found", 409], refusal(start.call(World::DIGEST))
    assert_nil @w.store.grant(grant["grant_id"])["deploy_id"], "no refused call bound a deploy"

    @w.registry.push(app_id, World::DIGEST)
    status, deploy = start.call(World::DIGEST)
    assert_equal 202, status
    Hosting::Deployer.new(@w.deps).run(deploy["deploy_id"])
    published = @w.journal.select { |entry| entry.first == :publish }.map { |entry| entry.last[:image_uri] }
    assert_equal ["#{grant["repository"]}@sha256:#{World::DIGEST}"], published, "only the grant's digest runs"
    assert_equal "succeeded", @w.call("GET", "/v1/deploys/#{deploy["deploy_id"]}").last["state"]
  end

  # No call to the control API, with or without a hosting token, yields
  # registry credentials without a grant: a refused grant call asks STS
  # for nothing.
  def test_a_refused_grant_makes_no_registry_credentials
    assert_equal ["session_invalid", 401], refusal(@w.call("POST", "/v1/push-grants", @w.grant_body, token: nil))
    assert_equal ["session_invalid", 401], refusal(@w.grant(token: "made-up-unknown-token-ccccccccccccc"))
    @w.grant
    assert_equal ["binding_mismatch", 409], refusal(@w.grant(action: "00000000-0000-4000-8000-000000000999"))
    assert_equal 1, @w.journal.count { |entry| entry.first == :push_credentials }, "only the issued grant made credentials"
  end
end
