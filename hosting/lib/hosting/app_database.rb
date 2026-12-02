module Hosting
  # Each app's database and login on the shared cluster, made and hardened
  # through the RDS Data API with the administrator secret (HA-12, ADR 0030
  # Database). Every statement is safe to repeat, and every deploy runs the
  # whole script again before the function is made or changed.
  #
  # DDL takes no bind parameters, so every name and the verifier are checked
  # against a strict pattern before they are written into a statement.
  #
  # The login may change a setting for its own session (SET), so the
  # settings are on the role and on the database, and the database guard
  # ends any statement that runs past the timeout (Jobs#database_guard). At
  # the size cap the database is closed: no new connection, every session of
  # the login ended, and the database read-only with its write privileges
  # revoked, until the figures or the guard see it under the cap again.
  class AppDatabase
    CONNECTION_LIMIT = 5
    SIZE_LIMIT = 1024**3
    STATEMENT_SECONDS = 25
    # The guard ends a statement this long after it started: the timeout
    # and a margin, so a statement the timeout ends is not counted twice.
    GUARD_SECONDS = STATEMENT_SECONDS + 5
    SETTINGS = { "idle_session_timeout" => "60s", "statement_timeout" => "#{STATEMENT_SECONDS}s", "temp_file_limit" => "256MB" }.freeze
    # temp_file_limit is a superuser setting the login cannot change, so it
    # is set on the role only.
    DATABASE_SETTINGS = SETTINGS.slice("idle_session_timeout", "statement_timeout").freeze
    ROLE_OPTIONS = "LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS".freeze
    # What the login may do in its own database, revoked while it is full.
    WRITE_PRIVILEGES = "CONNECT, CREATE, TEMPORARY".freeze

    def initialize(data_api)
      @sql = data_api
    end

    def self.login(app_id)
      raise ArgumentError, "bad app id" unless Ids::APP_ID.match?(app_id)
      "app_#{app_id}"
    end

    def ensure!(app_id, password, full: false)
      login = self.class.login(app_id)
      verifier = Scram.verifier(password)
      raise ArgumentError, "bad verifier" unless Scram::VERIFIER.match?(verifier)
      limit = full ? 0 : CONNECTION_LIMIT

      if exists?("pg_roles", "rolname", login)
        run("ALTER ROLE #{login} WITH #{ROLE_OPTIONS} PASSWORD '#{verifier}'")
      else
        run("CREATE ROLE #{login} WITH #{ROLE_OPTIONS} CONNECTION LIMIT #{limit} PASSWORD '#{verifier}'")
      end
      run("CREATE DATABASE #{login} OWNER #{login}") unless exists?("pg_database", "datname", login)
      run("REVOKE ALL ON DATABASE #{login} FROM PUBLIC")
      run("REVOKE CONNECT ON DATABASE postgres FROM PUBLIC")
      run("REVOKE CONNECT ON DATABASE template1 FROM PUBLIC")
      SETTINGS.each { |name, value| run("ALTER ROLE #{login} SET #{name} = '#{value}'") }
      DATABASE_SETTINGS.each { |name, value| run("ALTER DATABASE #{login} SET #{name} = '#{value}'") }
      full ? close!(app_id) : open!(app_id)
    end

    def drop!(app_id)
      login = self.class.login(app_id)
      run("DROP DATABASE IF EXISTS #{login} WITH (FORCE)")
      run("DROP ROLE IF EXISTS #{login}")
    end

    # Over the size cap (HA-12): no new connection, the database read-only
    # with its write privileges revoked, then every session of the login
    # ended, so none that was open goes on writing.
    def close!(app_id)
      login = self.class.login(app_id)
      run("ALTER ROLE #{login} CONNECTION LIMIT 0")
      run("ALTER DATABASE #{login} SET default_transaction_read_only = on")
      run("REVOKE #{WRITE_PRIVILEGES} ON DATABASE #{login} FROM #{login}")
      run("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'")
    end

    # Under the cap again: the login may connect and write.
    def open!(app_id)
      login = self.class.login(app_id)
      run("GRANT #{WRITE_PRIVILEGES} ON DATABASE #{login} TO #{login}")
      run("ALTER DATABASE #{login} RESET default_transaction_read_only")
      run("ALTER ROLE #{login} CONNECTION LIMIT #{CONNECTION_LIMIT}")
    end

    # {app_id => bytes} for every app database.
    def sizes
      run("SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname LIKE 'app\\_%'")
        .to_h { |(name, bytes)| [name.delete_prefix("app_"), Integer(bytes)] }
    end

    # Ends any app statement running past the timeout, which the login could
    # have turned off for its session (ADR 0030, Database).
    def end_long_statements!
      run("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename LIKE 'app\\_%' " \
          "AND state <> 'idle' AND now() - query_start > interval '#{GUARD_SECONDS} seconds'").length
    end

    private

    def exists?(catalog, column, value)
      !run("SELECT 1 FROM #{catalog} WHERE #{column} = '#{value}'").empty?
    end

    def run(statement)
      @sql.execute(statement)
    end
  end
end
