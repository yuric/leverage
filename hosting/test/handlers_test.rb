require_relative "test_helper"
require_relative "../handlers"

# The Lambda entry points' wiring, with real SDK clients that are built but
# never called: no request leaves the process.
class HandlersTest < Minitest::Test
  ENVIRONMENT = { "CLUSTER_ARN" => "arn:aws:rds:us-east-1:123456789012:cluster:made-up",
                  "CLUSTER_SECRET_ARN" => "arn:aws:secretsmanager:us-east-1:123456789012:secret:made-up",
                  "APPS_ACCOUNT_ID" => "123456789012", "CONTROL_FUNCTION_NAME" => "leverage-hosting-control" }.freeze

  def setup
    @saved = ENVIRONMENT.keys.to_h { |name| [name, ENV.fetch(name, nil)] }
    ENV.update(ENVIRONMENT)
    forget
  end

  def teardown
    @saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
    forget
  end

  def forget
    %i[@deps @guard_deps @wake_deps].each do |name|
      Hosting::Handlers.instance_variable_set(name, nil) if Hosting::Handlers.instance_variable_defined?(name)
    end
  end

  # The minute's guard runs inside a 55-second function: it never waits for
  # a resuming cluster, even when the default dependencies, which do, were
  # built first in the same process.
  def test_the_guard_waits_for_no_resume_whatever_was_built_first
    assert_equal Hosting::AwsAdapters::DataApi::RESUME_WAIT, Hosting::Handlers.deps.database.resume_wait
    assert_equal 0, Hosting::Handlers.guard_deps.database.resume_wait
    assert_equal Hosting::AwsAdapters::DataApi::RESUME_WAIT, Hosting::Handlers.deps.database.resume_wait,
                 "the guard's adapter leaves the default one as it was"

    forget
    assert_equal 0, Hosting::Handlers.guard_deps.database.resume_wait
    assert_equal Hosting::AwsAdapters::DataApi::RESUME_WAIT, Hosting::Handlers.deps.database.resume_wait
  end

  # The daily wake waits for a resume longer than one after a deeper
  # sleep has been seen to take (its function's timeout is longer still,
  # test_templates.py), and leaves the default and the guard's waits as
  # they were.
  def test_the_daily_wake_waits_longer_than_a_deep_resume
    assert_equal Hosting::Jobs::WAKE_WAIT, Hosting::Handlers.wake_deps.database.resume_wait
    assert_operator Hosting::Jobs::WAKE_WAIT, :>, 113
    assert_equal Hosting::AwsAdapters::DataApi::RESUME_WAIT, Hosting::Handlers.deps.database.resume_wait
    assert_equal 0, Hosting::Handlers.guard_deps.database.resume_wait
  end

  # A statement repeated for a resuming cluster gets a client that gives up
  # connecting and reading after the seconds it is given for each and
  # sends nothing twice; the first request keeps the SDK's defaults.
  def test_a_repeated_statement_gets_a_client_with_its_seconds_and_no_retry
    database = Hosting::Handlers.deps.database
    client = database.client_for_timeout.call(1, 7)
    assert_equal [1, 7, 0], [client.config.http_open_timeout, client.config.http_read_timeout, client.config.retry_limit]
    # The SDK's default standard mode ignores retry_limit and sends three times.
    assert_equal [1, "legacy"], [client.config.max_attempts, client.config.retry_mode]
    assert_same client, database.client_for_timeout.call(1, 7)
    refute_same client, database.client_for_timeout.call(1, 8)
    refute_same client, database.client_for_timeout.call(2, 7)
    first = database.instance_variable_get(:@client)
    assert_equal [60, 3], [first.config.http_read_timeout, first.config.retry_limit]
  end

  # An invoke a caller waits for (the router's 5- and 30-second waits) is
  # sent once: the SDK's standard retry mode would send it three times.
  def test_a_per_timeout_lambda_client_sends_once
    functions = Hosting::Handlers.deps.functions
    client = functions.client_for_timeout.call(5)
    assert_equal [5, 0, 1, "legacy"],
                 [client.config.http_read_timeout, client.config.retry_limit, client.config.max_attempts, client.config.retry_mode]
    assert_same client, functions.client_for_timeout.call(5)
    refute_same client, functions.client_for_timeout.call(30)
  end

  # Behaviour, not just configuration: a server that accepts and never
  # answers is connected to once, and the wait is the read timeout, not
  # three of them.
  def test_a_read_timeout_is_not_retried
    server = TCPServer.new("127.0.0.1", 0)
    accepted = 0
    acceptor = Thread.new { loop { (server.accept.tap { accepted += 1 }) } }
    config = Hosting::Handlers.deps.functions.client_for_timeout.call(1).config
    client = ::Aws::Lambda::Client.new(
      region: "us-east-1", endpoint: "http://127.0.0.1:#{server.addr[1]}", credentials: ::Aws::Credentials.new("a", "b"),
      http_read_timeout: 1, retry_limit: config.retry_limit, max_attempts: config.max_attempts, retry_mode: config.retry_mode
    )
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Seahorse::Client::NetworkingError) { client.invoke(function_name: "f") }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal 1, accepted
    assert_operator elapsed, :<, 2.5
  ensure
    acceptor&.kill
    server&.close
  end

  # Review of #291, finding 6: admission and the recount of the web app
  # places follow the control function's revision, which every update of
  # the stack moves on (a rollback, and a deploy of an earlier artifact,
  # included), read through the functions' adapter each time.
  def test_the_web_app_places_follow_the_control_functions_revision
    store = Hosting::Handlers.deps.store
    assert_kind_of Hosting::Generation, store.build
    assert_equal "leverage-hosting-control", store.build.function_name
    assert_same Hosting::Handlers.deps.functions, store.build.functions
  end

  def test_config_from_env_centralizes_handler_runtime_wiring
    config = Hosting::Config.from_env(
      "CLUSTER_ARN" => "arn:aws:rds:us-east-1:123456789012:cluster:made-up",
      "CLUSTER_SECRET_ARN" => "arn:aws:secretsmanager:us-east-1:123456789012:secret:made-up",
      "NAMES_TABLE" => "names-tbl",
      "RECORDS_TABLE" => "records-tbl",
      "FIGURES_TABLE" => "figures-tbl",
      "EDGE_STORE_ARN" => "arn:aws:cloudfront::123456789012:key-value-store/made-up",
      "CONTROL_FUNCTION_NAME" => "leverage-hosting-control",
      "SITES_BUCKET" => "sites-bkt",
      "ROUTER_LOG_GROUP" => "/aws/lambda/router",
      "CLUSTER_ID" => "cluster-1",
      "APPS_ACCOUNT_ID" => "123456789012",
      "PUSH_ROLE_ARN" => "arn:aws:iam::123456789012:role/push"
    )
    assert_equal "names-tbl", config.names_table
    assert_equal "records-tbl", config.records_table
    assert_equal "figures-tbl", config.figures_table
    assert_equal "sites-bkt", config.sites_bucket
    assert_equal "/aws/lambda/router", config.router_log_group
    assert_equal "cluster-1", config.cluster_id
    assert_equal "123456789012", config.apps_account_id
    assert_equal "arn:aws:iam::123456789012:role/push", config.push_role_arn
    assert_equal "leverage-hosting-control", config.control_function_name
  end
end
