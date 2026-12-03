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

  # HA-24: once the app is no longer wanted, the script makes nothing more
  # and raises Removed. It drops nothing: the database may be a live
  # app's, whose route is not retired yet, so what is left goes by the
  # removal's own steps (Deployer#finish_removal!).
  def test_ensure_makes_nothing_more_and_drops_nothing_once_the_app_is_no_longer_wanted
    fake = Fakes::Database.new([])
    wanted = true
    fake.define_singleton_method(:execute) do |sql|
      result = Fakes::Database.instance_method(:execute).bind_call(self, sql)
      wanted = false if sql.start_with?("CREATE ROLE")
      result
    end
    database = Hosting::AppDatabase.new(fake)
    assert_raises(Hosting::AppDatabase::Removed) { database.ensure!(APP_ID, "made-up-password", wanted: -> { wanted }) }
    assert_empty fake.statements.grep(/\ACREATE DATABASE/), "nothing made after the app was removed"
    assert_empty fake.statements.grep(/\ADROP/), "and nothing dropped"
    assert_equal [LOGIN], fake.roles.keys, "the login it had made is the caller's to remove"

    # Not wanted from the start, with a live app's login and database there.
    live = Fakes::Database.new([])
    Hosting::AppDatabase.new(live).ensure!(APP_ID, "made-up-password")
    live.statements.clear
    assert_raises(Hosting::AppDatabase::Removed) do
      Hosting::AppDatabase.new(live).ensure!(APP_ID, "made-up-password", wanted: -> { false })
    end
    assert_empty live.statements.grep(/\A(CREATE|DROP)/)
    assert_equal [[LOGIN], [LOGIN]], [live.roles.keys, live.databases.keys]

    # A failure of the script itself is Removed too, once the app is not wanted.
    database = database(raise_on: /\AALTER ROLE/, existing: true)
    assert_raises(Hosting::AppDatabase::Removed) { database.ensure!(APP_ID, "made-up-password", wanted: -> { false }) }
    assert_empty @sql.statements.grep(/\ADROP/)
    assert_empty @lines
  end

  # Spike checklist item 4 (infra/hosted-apps/README.md) reruns exactly
  # these statements through the Data API as the administrator: a first
  # deploy, a second deploy of the same app, the size read and a teardown.
  # infra/hosted-apps/test_templates.py checks that the README lists the
  # same lines, so a rerun follows the code. The fake refuses what Aurora
  # PostgreSQL 17 refused the administrator in the spike.
  SPIKE_ITEM_4 = <<~SQL.lines.map(&:chomp)
    SELECT 1 FROM pg_roles WHERE rolname = '<login>'
    CREATE ROLE <login> WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 5 PASSWORD '<verifier>'
    GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE
    SELECT 1 FROM pg_database WHERE datname = '<login>'
    CREATE DATABASE <login> OWNER <login>
    REVOKE ALL ON DATABASE <login> FROM PUBLIC
    REVOKE CONNECT ON DATABASE postgres FROM PUBLIC
    REVOKE CONNECT ON DATABASE template1 FROM PUBLIC
    ALTER ROLE <login> SET idle_session_timeout = '60s'
    ALTER ROLE <login> SET statement_timeout = '25s'
    ALTER ROLE <login> SET temp_file_limit = '256MB'
    GRANT CONNECT, CREATE, TEMPORARY ON DATABASE <login> TO <login>
    ALTER DATABASE <login> RESET default_transaction_read_only
    ALTER ROLE <login> CONNECTION LIMIT 5
    SELECT 1 FROM pg_roles WHERE rolname = '<login>'
    ALTER ROLE <login> WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS PASSWORD '<verifier>'
    GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE
    SELECT 1 FROM pg_database WHERE datname = '<login>'
    REVOKE ALL ON DATABASE <login> FROM PUBLIC
    REVOKE CONNECT ON DATABASE postgres FROM PUBLIC
    REVOKE CONNECT ON DATABASE template1 FROM PUBLIC
    ALTER ROLE <login> SET idle_session_timeout = '60s'
    ALTER ROLE <login> SET statement_timeout = '25s'
    ALTER ROLE <login> SET temp_file_limit = '256MB'
    GRANT CONNECT, CREATE, TEMPORARY ON DATABASE <login> TO <login>
    ALTER DATABASE <login> RESET default_transaction_read_only
    ALTER ROLE <login> CONNECTION LIMIT 5
    SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname LIKE 'app\\_%'
    SELECT 1 FROM pg_roles WHERE rolname = '<login>'
    GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE
    DROP DATABASE IF EXISTS <login> WITH (FORCE)
    DROP ROLE IF EXISTS <login>
  SQL

  def test_the_spike_item_4_procedure_is_what_the_code_runs_and_aurora_accepts
    fake = Fakes::Database.new([])
    database = Hosting::AppDatabase.new(fake)
    database.ensure!(APP_ID, "made-up-password")
    database.ensure!(APP_ID, "made-up-password")
    fake.sizes[LOGIN] = 7_815_695
    assert_equal({ APP_ID => 7_815_695 }, database.sizes.transform_values(&:to_i))
    database.drop!(APP_ID)

    ran = fake.statements.map do |sql|
      sql.gsub(LOGIN, "<login>").gsub(/'SCRAM-SHA-256\$[^']+'/, "'<verifier>'")
    end
    assert_equal SPIKE_ITEM_4, ran
    assert_empty fake.roles
    assert_empty fake.databases
  end
end
