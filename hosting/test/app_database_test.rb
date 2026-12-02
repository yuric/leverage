require_relative "test_helper"

# Closing and opening an app's database on the shared cluster (HA-12).
class AppDatabaseTest < Minitest::Test
  APP_ID = "aaaaaaaaaaaa".freeze
  LOGIN = "app_aaaaaaaaaaaa".freeze

  # Records every statement and raises on the ones the pattern matches.
  class Sql
    attr_reader :statements

    def initialize(raise_on: nil)
      @raise_on = raise_on
      @statements = []
    end

    def execute(sql)
      @statements << sql
      raise "made-up failure" if @raise_on&.match?(sql)
      []
    end
  end

  def database(raise_on: nil)
    @lines = []
    @sql = Sql.new(raise_on: raise_on)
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
end
