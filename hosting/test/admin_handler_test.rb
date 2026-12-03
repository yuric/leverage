require_relative "test_helper"
require_relative "../handlers"

# The admin function's entry point on a cold start, with every AWS client
# stubbed: a count call makes no request beyond its own counts, so nothing
# slow before the count's deadline starts (STS, for the registry) can use
# up the account service's read timeout.
class AdminHandlerTest < Minitest::Test
  ENVIRONMENT = {
    "NAMES_TABLE" => "names", "RECORDS_TABLE" => "records", "FIGURES_TABLE" => "figures",
    "APPS_DOMAIN" => "apps.example", "ACCOUNTS_WEB_ROLE_ARN" => World::WEB_ROLE,
    "ACCOUNTS_WORKER_ROLE_ARN" => World::WORKER_ROLE
  }.freeze

  def setup
    @saved_env = ENVIRONMENT.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    @saved_apps_account = ENV.fetch("APPS_ACCOUNT_ID", nil)
    ENV.update(ENVIRONMENT)
    ENV.delete("APPS_ACCOUNT_ID")
    @saved_aws = Aws.config.dup
    %i[@deps @admin].each { |name| Hosting::Handlers.instance_variable_set(name, nil) }
  end

  def teardown
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    ENV["APPS_ACCOUNT_ID"] = @saved_apps_account if @saved_apps_account
    Aws.config.replace(@saved_aws)
    %i[@deps @admin].each { |name| Hosting::Handlers.instance_variable_set(name, nil) }
  end

  def test_a_cold_count_call_asks_sts_nothing
    sts_calls = Queue.new
    queries = Queue.new
    Aws.config.update(
      stub_responses: true,
      sts: { stub_responses: { get_caller_identity: lambda { |context|
        sts_calls << context.operation_name
        { account: World::WEB_ROLE[/\d{12}/] }
      } } },
      dynamodb: { stub_responses: { query: lambda { |context|
        queries << context.params[:expression_attribute_values][":k"]
        { count: 1 }
      } } }
    )
    arn = World::WEB_ROLE.sub("arn:aws:iam::", "arn:aws:sts::").sub(":role/", ":assumed-role/") + "/session-1"
    event = { "rawPath" => "/admin/v1/app-counts", "requestContext" => { "http" => { "method" => "POST" },
                                                                         "authorizer" => { "iam" => { "userArn" => arn } } },
              "body" => JSON.generate({ "account_ids" => [World::ACCOUNT] }) }
    answer = Hosting::Handlers.admin(event: event, context: nil)
    assert_equal [200, { "live_apps" => { World::ACCOUNT => 1 } }], [answer[:statusCode] || answer["statusCode"],
                                                                     JSON.parse(answer[:body] || answer["body"])]
    assert_equal 0, sts_calls.size, "the admin function asked STS before counting"
    assert_equal 1, queries.size
  end

  # The registry is still there for the functions that use it: built on
  # its first call, once.
  def test_a_lazy_adapter_is_built_on_first_use_and_kept
    built = 0
    lazy = Hosting::Handlers::Lazy.new { built += 1; "repository" }
    assert_equal 0, built
    assert_equal ["REPOSITORY", "repository"], [lazy.upcase, lazy.downcase]
    assert_equal 1, built
  end
end
