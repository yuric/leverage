module Hosting
  # Each app's database and login on the shared cluster, made and hardened
  # through the RDS Data API with the administrator secret (HA-12, ADR 0030
  # Database). Every statement is safe to repeat, and every deploy runs the
  # whole script again before the function is made or changed.
  #
  # DDL takes no bind parameters, so every name and the verifier are checked
  # against a strict pattern before they are written into a statement.
  class AppDatabase
    CONNECTION_LIMIT = 5
    SIZE_LIMIT = 1024**3
    SETTINGS = { "idle_session_timeout" => "60s", "statement_timeout" => "25s", "temp_file_limit" => "256MB" }.freeze
    ROLE_OPTIONS = "LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS".freeze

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
      run("ALTER ROLE #{login} CONNECTION LIMIT #{limit}")
      run("CREATE DATABASE #{login} OWNER #{login}") unless exists?("pg_database", "datname", login)
      run("REVOKE ALL ON DATABASE #{login} FROM PUBLIC")
      run("REVOKE CONNECT ON DATABASE postgres FROM PUBLIC")
      run("REVOKE CONNECT ON DATABASE template1 FROM PUBLIC")
      SETTINGS.each { |name, value| run("ALTER ROLE #{login} SET #{name} = '#{value}'") }
    end

    def drop!(app_id)
      login = self.class.login(app_id)
      run("DROP DATABASE IF EXISTS #{login} WITH (FORCE)")
      run("DROP ROLE IF EXISTS #{login}")
    end

    def connection_limit!(app_id, limit)
      run("ALTER ROLE #{self.class.login(app_id)} CONNECTION LIMIT #{Integer(limit)}")
    end

    # {app_id => bytes} for every app database.
    def sizes
      run("SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname LIKE 'app\\_%'")
        .to_h { |(name, bytes)| [name.delete_prefix("app_"), Integer(bytes)] }
    end

    # Ends any app statement running over 60 seconds (ADR 0030, Database).
    def end_long_statements!
      run("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename LIKE 'app\\_%' " \
          "AND state <> 'idle' AND now() - query_start > interval '60 seconds'").length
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
