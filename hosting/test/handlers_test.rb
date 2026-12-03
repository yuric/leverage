require_relative "test_helper"
require_relative "../handlers"

# The Lambda entry points' wiring, with real SDK clients that are built but
# never called: no request leaves the process.
class HandlersTest < Minitest::Test
  ENVIRONMENT = { "CLUSTER_ARN" => "arn:aws:rds:us-east-1:123456789012:cluster:made-up",
                  "CLUSTER_SECRET_ARN" => "arn:aws:secretsmanager:us-east-1:123456789012:secret:made-up",
                  "APPS_ACCOUNT_ID" => "123456789012" }.freeze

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
    %i[@deps @guard_deps].each do |name|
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
end
