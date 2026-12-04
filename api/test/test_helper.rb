ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
require "rake"
require_relative "support/connection_budget"
require_relative "support/no_outside_network"

# The owner's password is hashed at bcrypt's lowest cost in tests, so
# Scenario's owner does not cost a quarter of a second each time.
ActiveModel::SecurePassword.min_cost = true

module ActiveSupport
  class TestCase
    # Run tests in parallel: one worker per processor, at most eight,
    # PARALLEL_WORKERS overriding (ConnectionBudget: every worker shares
    # one PostgreSQL server and its max_connections).
    parallelize(workers: ConnectionBudget.workers)

    # Each worker's database is loaded from db/structure.sql, which holds no
    # grants (pg_dump --no-privileges), and no rake task runs for it: grant
    # the application role there, as db:prepare does for the main one.
    parallelize_setup do |_worker|
      DatabaseTestHooks.grant_app_role
      DatabaseTestHooks.seed_imaginarium_catalog
    end

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    # The production gating, the rules engine (config/initializers/
    # leverage_gating.rb), set again before each test: the gating
    # conformance suite unsets the implementation after each of its tests,
    # and it runs in the same process.
    setup { Leverage::Gating.implementation = Leverage::Rules::Engine.new }

    # The count of wrong passwords is the process's (SignInThrottle), and
    # tests of several files send wrong passwords in one process.
    setup { Leverage::Http::SignInThrottle.reset! }

    # Fires the deferred state trigger (C7) before the test's transaction is
    # rolled back, so a test that changes tasks.state without an event for
    # that task fails here instead of passing because nothing commits.
    module FireDeferredConstraints
      def after_teardown
        DatabaseTestHooks.fire_deferred_constraints
      ensure
        super
      end
    end
    include FireDeferredConstraints
  end
end

module DatabaseTestHooks
  module_function

  # Applies db:grants (lib/tasks/db_grants.rake) on the current
  # connection, without setting leverage_api's password: no test logs in as
  # leverage_api, and a test's own transaction may be open.
  def grant_app_role
    Rails.application.load_tasks unless Rake::Task.task_defined?("db:grants")
    DbGrants.apply(ActiveRecord::Base.lease_connection, password: false)
  end

  # Rails' schema loader for tests and parallel workers does not run db:seed.
  def seed_imaginarium_catalog
    ImaginariumCatalog.install_launch!
  end

  def fire_deferred_constraints
    connection = ActiveRecord::Base.lease_connection
    return unless connection.transaction_open?

    connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
  rescue ActiveRecord::StatementInvalid => error
    # A transaction the test already aborted cannot run the statement; the
    # rollback that follows discards it anyway.
    raise unless error.cause.is_a?(PG::InFailedSqlTransaction)
  end
end

# rails/test_help reloads the test database from db/structure.sql when the
# schema changed (maintain_test_schema), with no rake task and so no grants:
# grant the application role there too, for a run in one process.
DatabaseTestHooks.grant_app_role
DatabaseTestHooks.seed_imaginarium_catalog

# The shared test support of milestone 2 (plan WP1): Scenario builds state,
# CommittingTestCase commits, StateTableCases reads the state table and
# OpenapiAssertions holds every request and response to openapi.json.
require_relative "support/scenario"
require_relative "support/committing_test_case"
require_relative "support/state_table_cases"
require_relative "support/openapi_assertions"
