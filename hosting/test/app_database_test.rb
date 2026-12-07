require_relative "test_helper"

# Making, closing, opening and dropping an app's database on the shared
# cluster (HA-12), and the fence on every statement made under the app's
# database lease (ADR 0035).
class AppDatabaseTest < Minitest::Test
  APP_ID = "aaaaaaaaaaaa".freeze
  LOGIN = "app_aaaaaaaaaaaa".freeze

  # Records every statement, a fenced one as its inner statement, and
  # raises on the ones the pattern matches.
  class Sql
    attr_reader :statements, :sent

    # existing: whether the login and its database exist already.
    def initialize(raise_on: nil, existing: false)
      @raise_on = raise_on
      @existing = existing
      @statements = []
      @sent = []
    end

    def execute(sql)
      @sent << sql
      statement = Fakes::Database.inner(sql)
      @statements << statement
      raise "made-up failure" if @raise_on&.match?(statement)
      # No database renamed for dropping is ever left here.
      @existing && statement.start_with?("SELECT 1 FROM") && !statement.include?("dropping_") ? [[1]] : []
    end
  end

  # A lease that is always still its holder's (DatabaseLease's check!,
  # token and making, as AppDatabase uses them).
  class Lease
    attr_reader :token, :checks

    def making
      yield
    end

    def initialize(token = 1, lost_after: nil)
      @token = token
      @checks = 0
      @lost_after = lost_after
    end

    def check!
      @checks += 1
      raise Hosting::DatabaseLease::Lost, "made-up lost lease" if @lost_after && @checks > @lost_after
    end
  end

  def database(raise_on: nil, existing: false)
    @lines = []
    @sql = Sql.new(raise_on: raise_on, existing: existing)
    Hosting::AppDatabase.new(@sql, log: ->(line) { @lines << line })
  end

  def lease
    Lease.new
  end

  def test_close_ends_new_connections_then_sessions_before_the_best_effort_steps
    database.close!(APP_ID, lease: lease)
    assert_equal ["ALTER ROLE #{LOGIN} CONNECTION LIMIT 0",
                  "PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{LOGIN}'",
                  "ALTER DATABASE #{LOGIN} SET default_transaction_read_only = on",
                  "REVOKE CONNECT, CREATE, TEMPORARY ON DATABASE #{LOGIN} FROM #{LOGIN}"], @sql.statements
    assert_empty @lines
  end

  def test_close_survives_a_read_only_setting_that_fails
    database(raise_on: /\AALTER DATABASE/).close!(APP_ID, lease: lease)
    assert_equal 4, @sql.statements.length
    assert_equal({ "event" => "database_close_step_failed", "app_id" => APP_ID, "step" => "read_only", "error" => "RuntimeError" },
                 @lines.first)
    assert_equal 1, @lines.length, "the revoke still ran"
  end

  def test_close_survives_a_revoke_that_fails
    database(raise_on: /\AREVOKE/).close!(APP_ID, lease: lease)
    assert_equal({ "event" => "database_close_step_failed", "app_id" => APP_ID, "step" => "revoke", "error" => "RuntimeError" },
                 @lines.first)
    assert_equal 1, @lines.length
  end

  def test_close_raises_when_a_required_step_fails
    assert_raises(RuntimeError) { database(raise_on: /CONNECTION LIMIT 0/).close!(APP_ID, lease: lease) }
    assert_equal 1, @sql.statements.length, "nothing else runs after the connection limit fails"
    assert_raises(RuntimeError) { database(raise_on: /pg_terminate_backend/).close!(APP_ID, lease: lease) }
  end

  def test_ensure_never_sets_a_database_level_setting
    database(raise_on: /\AALTER DATABASE \w+ (SET|RESET) /).ensure!(APP_ID, "made-up-password", lease: lease)
    refute(@sql.statements.any? { |sql| sql.start_with?("ALTER DATABASE") && sql.include?(" SET ") })
    assert_includes @sql.statements, "ALTER ROLE #{LOGIN} SET statement_timeout = '25s'"
  end

  def test_open_grants_and_resets_best_effort_then_restores_the_limit_last
    database(raise_on: /\A(GRANT|ALTER DATABASE)/).open!(APP_ID, lease: lease)
    assert_equal "ALTER ROLE #{LOGIN} CONNECTION LIMIT 5", @sql.statements.last
    assert_equal %w[grant reset_read_only], @lines.map { |line| line["step"] }
    assert_raises(RuntimeError) { database(raise_on: /CONNECTION LIMIT/).open!(APP_ID, lease: lease) }
  end

  # The guard's pass ends an app statement running past the statement
  # timeout and its margin, and an app session idle past the idle timeout
  # and its margin, in one statement: either timeout may have been turned
  # off for the session, or on the login itself.
  def test_the_guard_ends_long_statements_and_idle_sessions_in_one_statement
    assert_equal 0, database.end_long_statements!
    assert_equal ["SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename LIKE 'app\\_%' " \
                  "AND ((state <> 'idle' AND now() - query_start > interval '30 seconds') " \
                  "OR (state = 'idle' AND now() - state_change > interval '70 seconds'))"], @sql.statements
    assert_equal 60, Hosting::AppDatabase::IDLE_SECONDS
    assert_equal 70, Hosting::AppDatabase::IDLE_GUARD_SECONDS
    assert_equal "#{Hosting::AppDatabase::IDLE_SECONDS}s", Hosting::AppDatabase::SETTINGS["idle_session_timeout"]
  end

  # Once a run, the guard sets both timeouts on every app login again, and
  # removes either one where it was set for the login in one database only,
  # which would take precedence over the login's own. Each login is its own
  # subtransaction that waits at most a second for a lock: a login it
  # cannot change now (dropped meanwhile, or its row held by another
  # session) is passed over with a notice, and the others are still set.
  def test_the_guard_sets_every_logins_timeouts_again_in_one_statement
    database.reassert_timeouts!
    assert_equal ["DO $timeouts$ DECLARE app_login name; app_database name; BEGIN " \
                  "SET LOCAL lock_timeout = '1s'; " \
                  "FOR app_login IN SELECT r.rolname FROM pg_roles r WHERE r.rolname LIKE 'app\\_%' " \
                  "AND NOT EXISTS (SELECT 1 FROM pg_db_role_setting s WHERE s.setrole = r.oid AND s.setdatabase = 0 " \
                  "AND s.setconfig @> ARRAY['idle_session_timeout=60s', 'statement_timeout=25s']) LOOP BEGIN " \
                  "EXECUTE format('ALTER ROLE %I SET idle_session_timeout = %L', app_login, '60s'); " \
                  "EXECUTE format('ALTER ROLE %I SET statement_timeout = %L', app_login, '25s'); " \
                  "EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'timeouts of % not set: %', app_login, SQLSTATE; END; END LOOP; " \
                  "FOR app_login, app_database IN SELECT r.rolname, d.datname FROM pg_db_role_setting s " \
                  "JOIN pg_roles r ON r.oid = s.setrole JOIN pg_database d ON d.oid = s.setdatabase " \
                  "WHERE r.rolname LIKE 'app\\_%' AND EXISTS (SELECT 1 FROM unnest(s.setconfig) c " \
                  "WHERE split_part(c, '=', 1) IN ('idle_session_timeout', 'statement_timeout')) LOOP BEGIN " \
                  "EXECUTE format('ALTER ROLE %I IN DATABASE %I RESET idle_session_timeout', app_login, app_database); " \
                  "EXECUTE format('ALTER ROLE %I IN DATABASE %I RESET statement_timeout', app_login, app_database); " \
                  "EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'timeouts of % in % not reset: %', app_login, app_database, SQLSTATE; " \
                  "END; END LOOP; END $timeouts$"],
                 @sql.statements
  end

  # A login whose own settings already hold both values is not changed,
  # so an awake minute rewrites no catalog row that needs no change; nor
  # is a per-database row that holds neither timeout. The values are the
  # ones ensure! sets, written as PostgreSQL keeps them in setconfig.
  def test_the_guard_changes_only_logins_whose_timeouts_differ
    sql = Hosting::AppDatabase::TIMEOUTS_AGAIN
    held = Hosting::AppDatabase::TIMEOUTS.map { |name| "'#{name}=#{Hosting::AppDatabase::SETTINGS.fetch(name)}'" }.join(", ")
    assert_equal "'idle_session_timeout=60s', 'statement_timeout=25s'", held
    assert_includes sql, "AND NOT EXISTS (SELECT 1 FROM pg_db_role_setting s WHERE s.setrole = r.oid AND s.setdatabase = 0 " \
                         "AND s.setconfig @> ARRAY[#{held}]) LOOP BEGIN "
    assert_includes sql, "AND EXISTS (SELECT 1 FROM unnest(s.setconfig) c " \
                         "WHERE split_part(c, '=', 1) IN ('idle_session_timeout', 'statement_timeout')) LOOP BEGIN "
  end

  # On Aurora PostgreSQL 16 and later the administrator, a member of
  # rds_superuser and not a superuser, must be able to SET ROLE to the login
  # to make a database it owns, and must inherit the login's rights to drop
  # it (spike item 4).
  GRANT = "GRANT #{LOGIN} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE".freeze

  def test_ensure_grants_the_administrator_the_login_before_creating_its_database
    database.ensure!(APP_ID, "made-up-password", lease: lease)
    grant = @sql.statements.index(GRANT)
    create_role = @sql.statements.index { |sql| sql.start_with?("CREATE ROLE #{LOGIN} ") }
    create_database = @sql.statements.index("CREATE DATABASE making_#{LOGIN}_1 ALLOW_CONNECTIONS false")
    assert grant && create_role && create_database
    assert_operator create_role, :<, grant
    assert_operator grant, :<, create_database
  end

  def test_ensure_grants_the_administrator_the_login_on_a_later_deploy_too
    database(existing: true).ensure!(APP_ID, "made-up-password", lease: lease)
    assert_includes @sql.statements, GRANT
    refute(@sql.statements.any? { |sql| sql.start_with?("CREATE ") })
  end

  # The administrator may not name NOSUPERUSER or NOREPLICATION in ALTER
  # ROLE (permission denied); the login never had either, and CREATE ROLE
  # still names both.
  def test_a_later_deploy_alters_the_login_without_the_superuser_and_replication_options
    database(existing: true).ensure!(APP_ID, "made-up-password", lease: lease)
    alter = @sql.statements.grep(/\AALTER ROLE #{LOGIN} WITH /).sole
    assert_match(/\AALTER ROLE #{LOGIN} WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS PASSWORD 'SCRAM-SHA-256\$4096:/, alter)
    refute_match(/SUPERUSER|REPLICATION/, alter)
    database.ensure!(APP_ID, "made-up-password", lease: lease)
    assert_match(/\ACREATE ROLE #{LOGIN} WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS /,
                 @sql.statements.grep(/\ACREATE ROLE/).sole)
  end

  # Under a lease every statement that changes anything is fenced with its
  # token, and the lease is checked before each; the two that cannot run
  # in a transaction (CREATE DATABASE and DROP DATABASE) are sent alone,
  # after a check, and never name the app's database: it is made sealed
  # under the holder's own name, the administrator's, and published by
  # one fenced transaction that renames it and gives it to the login, and
  # dropped under the name a fenced rename gave it.
  def test_every_changing_statement_under_a_lease_is_fenced_and_checked_first
    held = lease
    database.ensure!(APP_ID, "made-up-password", lease: held)
    changing = @sql.sent.grep_v(/\ASELECT /)
    alone = changing.grep_v(/\ADO \$fence\$/)
    assert_equal ["CREATE DATABASE making_#{LOGIN}_1 ALLOW_CONNECTIONS false"], alone
    assert_includes @sql.statements, "ALTER DATABASE making_#{LOGIN}_1 RENAME TO #{LOGIN}; ALTER DATABASE #{LOGIN} OWNER TO #{LOGIN}"
    assert(changing.grep(/\ADO \$fence\$/).all? { |sql| sql.include?("VALUES ('#{LOGIN}', 1)") })
    assert_equal changing.length, held.checks, "one check before each"

    database(existing: true).drop!(APP_ID, lease: held = lease)
    alone = @sql.sent.grep_v(/\A(SELECT |DO \$fence\$)/)
    assert_equal ["DROP DATABASE IF EXISTS dropping_#{LOGIN} WITH (FORCE)"], alone, "only the condemned name is dropped"
    assert_equal @sql.sent.grep_v(/\ASELECT /).length, held.checks
  end

  def test_drop_renames_the_database_under_the_fence_before_it_drops_it
    database(existing: true).drop!(APP_ID, lease: lease)
    assert_equal [GRANT, "ALTER ROLE #{LOGIN} CONNECTION LIMIT 0", "ALTER DATABASE #{LOGIN} ALLOW_CONNECTIONS false",
                  "PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{LOGIN}'",
                  "ALTER DATABASE #{LOGIN} RENAME TO dropping_#{LOGIN}",
                  "DROP DATABASE IF EXISTS dropping_#{LOGIN} WITH (FORCE)", "DROP ROLE IF EXISTS #{LOGIN}"],
                 @sql.statements.grep_v(/\ASELECT /)
  end

  # No login left (a teardown run again): nothing to grant, rename or
  # drop but the login, which is safe to repeat.
  def test_drop_without_a_login_grants_nothing
    database.drop!(APP_ID, lease: lease)
    assert_equal ["DROP ROLE IF EXISTS #{LOGIN}"], @sql.statements.grep_v(/\ASELECT/)
  end

  # What a stopped drop renamed, and what holders made and never
  # published, go with the next drop, and only those.
  def test_drop_takes_what_a_stopped_drop_or_an_unpublished_making_left
    fake = Fakes::Database.new([])
    fake.roles[LOGIN] = { inherit: true, set: true }
    %W[dropping_#{LOGIN} making_#{LOGIN}_3 making_#{LOGIN}_4].each { |name| fake.databases[name] = LOGIN }
    fake.databases["making_app_bbbbbbbbbbbb_3"] = "app_bbbbbbbbbbbb"
    Hosting::AppDatabase.new(fake).drop!(APP_ID, lease: Lease.new(5))
    assert_equal ["making_app_bbbbbbbbbbbb_3"], fake.databases.keys
    assert_empty fake.roles
  end

  # A holder that lost the lease while it paused runs nothing more: the
  # next holder raised the database's fence first, and every statement of
  # the earlier one meets it, a password change and a drop included.
  def test_a_holder_whose_fence_was_passed_runs_nothing
    fake = Fakes::Database.new([])
    database = Hosting::AppDatabase.new(fake)
    database.raise_fence!(APP_ID, 1)
    database.ensure!(APP_ID, "made-up-password", lease: Lease.new(1))
    database.raise_fence!(APP_ID, 2)
    fake.statements.clear
    assert_raises(Hosting::AppDatabase::Fenced) { database.ensure!(APP_ID, "made-up-other", lease: Lease.new(1)) }
    assert_raises(Hosting::AppDatabase::Fenced) { database.drop!(APP_ID, lease: Lease.new(1)) }
    assert_empty fake.statements.grep_v(/\ASELECT /), "nothing ran"
    assert_equal [[LOGIN], [LOGIN]], [fake.roles.keys, fake.databases.keys]
    assert_equal 2, fake.fences[LOGIN]
  end

  # A lease found lost before a statement stops the script there.
  def test_a_lost_lease_stops_the_script_before_its_next_statement
    db = database
    assert_raises(Hosting::DatabaseLease::Lost) { db.ensure!(APP_ID, "made-up-password", lease: Lease.new(1, lost_after: 1)) }
    assert_equal 1, @sql.statements.grep_v(/\ASELECT/).length, "the first statement ran, nothing after it"
  end

  # making: called for the login and for the database, each before the
  # first statement that makes it and only when it is not there.
  def test_making_is_called_for_each_only_when_it_is_not_there
    made = []
    db = database
    db.ensure!(APP_ID, "made-up-password", lease: lease, making: lambda { |resource|
      made << [resource, @sql.statements.grep(/\ACREATE /).length]
    })
    assert_equal [[:login, 0], [:database, 1]], made, "each before its CREATE"
    made.clear
    database(existing: true).ensure!(APP_ID, "made-up-password", lease: lease, making: ->(*args) { made << args })
    assert_empty made
  end

  # Spike checklist item 4 (infra/hosted-apps/README.md) reruns exactly
  # these statements through the Data API as the administrator: a first
  # deploy, a second deploy of the same app, the size read and a teardown,
  # each under a lease whose token is <token> (one more each time).
  # infra/hosted-apps/test_templates.py checks that the README lists the
  # same lines, so a rerun follows the code. The fake refuses what Aurora
  # PostgreSQL 17 refused the administrator in the spike.
  FENCE = "DO $fence$ BEGIN INSERT INTO leverage_database_fences AS f VALUES ('<login>', <token>) ON CONFLICT (login) DO UPDATE " \
          "SET token = EXCLUDED.token WHERE f.token <= EXCLUDED.token; IF NOT FOUND THEN RAISE EXCEPTION 'leverage_fenced'; END IF;".freeze
  SPIKE_ITEM_4 = <<~SQL.lines.map(&:chomp)
    CREATE TABLE IF NOT EXISTS leverage_database_fences (login name PRIMARY KEY, token bigint NOT NULL)
    #{FENCE} NULL; END $fence$
    SELECT datname FROM pg_database WHERE starts_with(datname, 'making_<login>_')
    SELECT 1 FROM pg_roles WHERE rolname = '<login>'
    SELECT 1 FROM pg_database WHERE datname = '<login>'
    #{FENCE} CREATE ROLE <login> WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 5 PASSWORD '<verifier>'; END $fence$
    #{FENCE} GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE; END $fence$
    CREATE DATABASE making_<login>_1 ALLOW_CONNECTIONS false
    #{FENCE} REVOKE ALL ON DATABASE making_<login>_1 FROM PUBLIC; END $fence$
    #{FENCE} ALTER DATABASE making_<login>_1 RENAME TO <login>; ALTER DATABASE <login> OWNER TO <login>; END $fence$
    #{FENCE} REVOKE ALL ON DATABASE <login> FROM PUBLIC; END $fence$
    #{FENCE} REVOKE CONNECT ON DATABASE postgres FROM PUBLIC; END $fence$
    #{FENCE} REVOKE CONNECT ON DATABASE template1 FROM PUBLIC; END $fence$
    #{FENCE} ALTER ROLE <login> SET idle_session_timeout = '60s'; END $fence$
    #{FENCE} ALTER ROLE <login> SET statement_timeout = '25s'; END $fence$
    #{FENCE} ALTER ROLE <login> SET temp_file_limit = '256MB'; END $fence$
    #{FENCE} ALTER DATABASE <login> ALLOW_CONNECTIONS true; END $fence$
    #{FENCE} GRANT CONNECT, CREATE, TEMPORARY ON DATABASE <login> TO <login>; END $fence$
    #{FENCE} ALTER DATABASE <login> RESET default_transaction_read_only; END $fence$
    #{FENCE} ALTER ROLE <login> CONNECTION LIMIT 5; END $fence$
    CREATE TABLE IF NOT EXISTS leverage_database_fences (login name PRIMARY KEY, token bigint NOT NULL)
    #{FENCE} NULL; END $fence$
    SELECT datname FROM pg_database WHERE starts_with(datname, 'making_<login>_')
    SELECT 1 FROM pg_roles WHERE rolname = '<login>'
    SELECT 1 FROM pg_database WHERE datname = '<login>'
    SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname = '<login>'
    #{FENCE} ALTER ROLE <login> WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS PASSWORD '<verifier>'; END $fence$
    #{FENCE} GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE; END $fence$
    #{FENCE} REVOKE ALL ON DATABASE <login> FROM PUBLIC; END $fence$
    #{FENCE} REVOKE CONNECT ON DATABASE postgres FROM PUBLIC; END $fence$
    #{FENCE} REVOKE CONNECT ON DATABASE template1 FROM PUBLIC; END $fence$
    #{FENCE} ALTER ROLE <login> SET idle_session_timeout = '60s'; END $fence$
    #{FENCE} ALTER ROLE <login> SET statement_timeout = '25s'; END $fence$
    #{FENCE} ALTER ROLE <login> SET temp_file_limit = '256MB'; END $fence$
    #{FENCE} ALTER DATABASE <login> ALLOW_CONNECTIONS true; END $fence$
    #{FENCE} GRANT CONNECT, CREATE, TEMPORARY ON DATABASE <login> TO <login>; END $fence$
    #{FENCE} ALTER DATABASE <login> RESET default_transaction_read_only; END $fence$
    #{FENCE} ALTER ROLE <login> CONNECTION LIMIT 5; END $fence$
    SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname LIKE 'app\\_%'
    CREATE TABLE IF NOT EXISTS leverage_database_fences (login name PRIMARY KEY, token bigint NOT NULL)
    #{FENCE} NULL; END $fence$
    SELECT 1 FROM pg_database WHERE datname = 'dropping_<login>'
    SELECT datname FROM pg_database WHERE starts_with(datname, 'making_<login>_')
    SELECT 1 FROM pg_database WHERE datname = '<login>'
    SELECT 1 FROM pg_roles WHERE rolname = '<login>'
    #{FENCE} GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE; END $fence$
    #{FENCE} ALTER ROLE <login> CONNECTION LIMIT 0; END $fence$
    #{FENCE} ALTER DATABASE <login> ALLOW_CONNECTIONS false; END $fence$
    #{FENCE} PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '<login>'; END $fence$
    #{FENCE} ALTER DATABASE <login> RENAME TO dropping_<login>; END $fence$
    DROP DATABASE IF EXISTS dropping_<login> WITH (FORCE)
    #{FENCE} DROP ROLE IF EXISTS <login>; END $fence$
  SQL

  def test_the_spike_item_4_procedure_is_what_the_code_runs_and_aurora_accepts
    fake = Fakes::Database.new([])
    database = Hosting::AppDatabase.new(fake)
    [1, 2].each do |token|
      database.raise_fence!(APP_ID, token)
      database.ensure!(APP_ID, "made-up-password", lease: Lease.new(token))
    end
    fake.sizes[LOGIN] = 7_815_695
    assert_equal({ APP_ID => 7_815_695 }, database.sizes.transform_values(&:to_i))
    database.raise_fence!(APP_ID, 3)
    database.drop!(APP_ID, lease: Lease.new(3))

    ran = fake.sent.map do |sql|
      sql.gsub(LOGIN, "<login>").gsub(/'SCRAM-SHA-256\$[^']+'/, "'<verifier>'").sub(/VALUES \('<login>', \d+\)/, "VALUES ('<login>', <token>)")
    end
    assert_equal SPIKE_ITEM_4, ran
    assert_empty fake.roles
    assert_empty fake.databases
  end
end
