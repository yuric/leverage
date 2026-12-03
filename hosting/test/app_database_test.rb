require_relative "test_helper"

# Closing and opening an app's database on the shared cluster (HA-12).
class AppDatabaseTest < Minitest::Test
  APP_ID = "aaaaaaaaaaaa".freeze
  LOGIN = "app_aaaaaaaaaaaa".freeze

  # Records every statement and raises on the ones the pattern matches.
  class Sql
    attr_reader :statements

    # existing: whether the login and its database exist already.
    def initialize(raise_on: nil, existing: false)
      @raise_on = raise_on
      @existing = existing
      @statements = []
    end

    def execute(sql)
      @statements << sql
      raise "made-up failure" if @raise_on&.match?(sql)
      @existing && sql.start_with?("SELECT 1 FROM") ? [[1]] : []
    end
  end

  def database(raise_on: nil, existing: false)
    @lines = []
    @sql = Sql.new(raise_on: raise_on, existing: existing)
    Hosting::AppDatabase.new(@sql, log: ->(line) { @lines << line })
  end

  def test_close_ends_new_connections_then_sessions_before_the_best_effort_steps
    database.close!(APP_ID)
    assert_equal ["ALTER ROLE #{LOGIN} CONNECTION LIMIT 0",
                  "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{LOGIN}'",
                  "ALTER DATABASE #{LOGIN} SET default_transaction_read_only = on",
                  "REVOKE CONNECT, CREATE, TEMPORARY ON DATABASE #{LOGIN} FROM #{LOGIN}"], @sql.statements
    assert_empty @lines
  end

  def test_close_survives_a_read_only_setting_that_fails
    database(raise_on: /\AALTER DATABASE/).close!(APP_ID)
    assert_equal 4, @sql.statements.length
    assert_equal({ "event" => "database_close_step_failed", "app_id" => APP_ID, "step" => "read_only", "error" => "RuntimeError" },
                 @lines.first)
    assert_equal 1, @lines.length, "the revoke still ran"
  end

  def test_close_survives_a_revoke_that_fails
    database(raise_on: /\AREVOKE/).close!(APP_ID)
    assert_equal({ "event" => "database_close_step_failed", "app_id" => APP_ID, "step" => "revoke", "error" => "RuntimeError" },
                 @lines.first)
    assert_equal 1, @lines.length
  end

  def test_close_raises_when_a_required_step_fails
    assert_raises(RuntimeError) { database(raise_on: /CONNECTION LIMIT 0/).close!(APP_ID) }
    assert_equal 1, @sql.statements.length, "nothing else runs after the connection limit fails"
    assert_raises(RuntimeError) { database(raise_on: /pg_terminate_backend/).close!(APP_ID) }
  end

  def test_ensure_never_sets_a_database_level_setting
    database(raise_on: /\AALTER DATABASE/).ensure!(APP_ID, "made-up-password")
    refute(@sql.statements.any? { |sql| sql.start_with?("ALTER DATABASE") && sql.include?(" SET ") })
    assert_includes @sql.statements, "ALTER ROLE #{LOGIN} SET statement_timeout = '25s'"
  end

  def test_open_grants_and_resets_best_effort_then_restores_the_limit_last
    database(raise_on: /\A(GRANT|ALTER DATABASE)/).open!(APP_ID)
    assert_equal "ALTER ROLE #{LOGIN} CONNECTION LIMIT 5", @sql.statements.last
    assert_equal %w[grant reset_read_only], @lines.map { |line| line["step"] }
    assert_raises(RuntimeError) { database(raise_on: /CONNECTION LIMIT/).open!(APP_ID) }
  end

  # On Aurora PostgreSQL 16 and later the administrator, a member of
  # rds_superuser and not a superuser, must be able to SET ROLE to the login
  # to make a database it owns, and must inherit the login's rights to drop
  # it (spike item 4).
  GRANT = "GRANT #{LOGIN} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE".freeze

  def test_ensure_grants_the_administrator_the_login_before_creating_its_database
    database.ensure!(APP_ID, "made-up-password")
    grant = @sql.statements.index(GRANT)
    create_role = @sql.statements.index { |sql| sql.start_with?("CREATE ROLE #{LOGIN} ") }
    create_database = @sql.statements.index("CREATE DATABASE #{LOGIN} OWNER #{LOGIN}")
    assert grant && create_role && create_database
    assert_operator create_role, :<, grant
    assert_operator grant, :<, create_database
  end

  def test_ensure_grants_the_administrator_the_login_on_a_later_deploy_too
    database(existing: true).ensure!(APP_ID, "made-up-password")
    assert_includes @sql.statements, GRANT
    refute(@sql.statements.any? { |sql| sql.start_with?("CREATE ") })
  end

  # The administrator may not name NOSUPERUSER or NOREPLICATION in ALTER
  # ROLE (permission denied); the login never had either, and CREATE ROLE
  # still names both.
  def test_a_later_deploy_alters_the_login_without_the_superuser_and_replication_options
    database(existing: true).ensure!(APP_ID, "made-up-password")
    alter = @sql.statements.grep(/\AALTER ROLE #{LOGIN} WITH /).sole
    assert_match(/\AALTER ROLE #{LOGIN} WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS PASSWORD 'SCRAM-SHA-256\$4096:/, alter)
    refute_match(/SUPERUSER|REPLICATION/, alter)
    database.ensure!(APP_ID, "made-up-password")
    assert_match(/\ACREATE ROLE #{LOGIN} WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS /,
                 @sql.statements.grep(/\ACREATE ROLE/).sole)
  end

  def test_drop_grants_the_administrator_the_login_before_dropping_its_database
    database(existing: true).drop!(APP_ID)
    assert_equal [GRANT, "DROP DATABASE IF EXISTS #{LOGIN} WITH (FORCE)", "DROP ROLE IF EXISTS #{LOGIN}"],
                 @sql.statements.grep_v(/\ASELECT/)
  end

  # No login left (a teardown run again): nothing to grant, and the drops
  # are still safe to repeat.
  def test_drop_without_a_login_grants_nothing
    database.drop!(APP_ID)
    assert_equal ["DROP DATABASE IF EXISTS #{LOGIN} WITH (FORCE)", "DROP ROLE IF EXISTS #{LOGIN}"],
                 @sql.statements.grep_v(/\ASELECT/)
  end
end
