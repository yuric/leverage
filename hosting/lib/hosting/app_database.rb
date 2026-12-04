module Hosting
  # Each app's database and login on the shared cluster, made and hardened
  # through the RDS Data API with the administrator secret (HA-12, ADR 0030
  # Database). Every statement is safe to repeat, and every deploy runs the
  # whole script again before the function is made or changed.
  #
  # DDL takes no bind parameters, so every name and the verifier are checked
  # against a strict pattern before they are written into a statement.
  #
  # The login owns its database and may change a setting for its own
  # session (SET), so the timeouts are on the role, which only the
  # administrator can change, and the database guard ends any statement
  # that runs past the timeout (Jobs#database_guard). At the size cap the
  # database is closed: its connection limit goes to 0 and every session of
  # the login is ended. Those two steps are required. Making the database
  # read-only and revoking the login's write privileges are best effort,
  # because the login owns the database and may override both with SET or
  # as its owner; a failure of either is logged, not raised. The database
  # stays closed until the figures or the guard see it under the cap again.
  class AppDatabase
    CONNECTION_LIMIT = 5
    SIZE_LIMIT = 1024**3
    STATEMENT_SECONDS = 25
    # The guard ends a statement this long after it started: the timeout
    # and a margin, so a statement the timeout ends is not counted twice.
    GUARD_SECONDS = STATEMENT_SECONDS + 5
    SETTINGS = { "idle_session_timeout" => "60s", "statement_timeout" => "#{STATEMENT_SECONDS}s", "temp_file_limit" => "256MB" }.freeze
    ROLE_OPTIONS = "LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS".freeze
    # ALTER ROLE leaves out NOSUPERUSER and NOREPLICATION: the administrator
    # is not a superuser and may not name either (spike item 4). CREATE ROLE
    # names both, and nothing the hosting service runs ever grants them.
    ALTER_OPTIONS = "LOGIN NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS".freeze
    # What the login may do in its own database, revoked while it is full.
    WRITE_PRIVILEGES = "CONNECT, CREATE, TEMPORARY".freeze

    def initialize(data_api, log: ->(_line) {})
      @sql = data_api
      @log = log
    end

    def self.login(app_id)
      raise ArgumentError, "bad app id" unless Ids::APP_ID.match?(app_id)
      "app_#{app_id}"
    end

    # The app is being removed: ensure! made nothing more, and what there
    # is of its login and database is the caller's to remove.
    class Removed < StandardError; end

    # wanted answers whether the app may still have a database: false once
    # a removal or teardown has begun (HA-24). Each removal marks the app
    # before it drops, and drops only once, so a deploy that waited inside
    # this script (for a resuming cluster, or between two statements) could
    # otherwise make the login and database again after the drop. So the
    # script asks before each CREATE, and asks again once it has ended,
    # whether it succeeded or not: if the app is no longer wanted then, it
    # raises Removed. It drops nothing: the database may be a live app's,
    # whose route the removal has not retired yet, and a drop here would
    # leave the app answering without it. The caller removes what is left
    # by the removal's own steps, the route first (Deployer#finish_removal!),
    # after its last write, so whichever comes first, the removal's drop or
    # this last question, nothing is left behind.
    def ensure!(app_id, password, full: false, wanted: -> { true })
      login = self.class.login(app_id)
      verifier = Scram.verifier(password)
      raise ArgumentError, "bad verifier" unless Scram::VERIFIER.match?(verifier)
      limit = full ? 0 : CONNECTION_LIMIT

      begin
        if exists?("pg_roles", "rolname", login)
          run("ALTER ROLE #{login} WITH #{ALTER_OPTIONS} PASSWORD '#{verifier}'")
        else
          raise Removed unless wanted.call
          run("CREATE ROLE #{login} WITH #{ROLE_OPTIONS} CONNECTION LIMIT #{limit} PASSWORD '#{verifier}'")
        end
        administer!(login)
        unless exists?("pg_database", "datname", login)
          raise Removed unless wanted.call
          run("CREATE DATABASE #{login} OWNER #{login}")
        end
        run("REVOKE ALL ON DATABASE #{login} FROM PUBLIC")
        run("REVOKE CONNECT ON DATABASE postgres FROM PUBLIC")
        run("REVOKE CONNECT ON DATABASE template1 FROM PUBLIC")
        SETTINGS.each { |name, value| run("ALTER ROLE #{login} SET #{name} = '#{value}'") }
        full ? close!(app_id) : open!(app_id)
      ensure
        raise Removed unless wanted.call
      end
    end

    # Whether any of the app's login or database is there: a making of
    # them that stopped part way is one to adopt (Deployer#own_resource!).
    def present?(app_id)
      login = self.class.login(app_id)
      exists?("pg_roles", "rolname", login) || exists?("pg_database", "datname", login)
    end

    def drop!(app_id)
      login = self.class.login(app_id)
      administer!(login) if exists?("pg_roles", "rolname", login)
      run("DROP DATABASE IF EXISTS #{login} WITH (FORCE)")
      run("DROP ROLE IF EXISTS #{login}")
    end

    # Over the size cap (HA-12): no new connection, then every session of
    # the login ended. Both are required. Read-only and the revoke follow,
    # best effort.
    def close!(app_id)
      login = self.class.login(app_id)
      run("ALTER ROLE #{login} CONNECTION LIMIT 0")
      run("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'")
      best_effort(app_id, "read_only") { run("ALTER DATABASE #{login} SET default_transaction_read_only = on") }
      best_effort(app_id, "revoke") { run("REVOKE #{WRITE_PRIVILEGES} ON DATABASE #{login} FROM #{login}") }
    end

    # Under the cap again: the login may connect and write. The grant and
    # the reset are best effort; the connection limit comes last and is
    # required.
    def open!(app_id)
      login = self.class.login(app_id)
      best_effort(app_id, "grant") { run("GRANT #{WRITE_PRIVILEGES} ON DATABASE #{login} TO #{login}") }
      best_effort(app_id, "reset_read_only") { run("ALTER DATABASE #{login} RESET default_transaction_read_only") }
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

    # On PostgreSQL 16 and later a role that is not a superuser makes a
    # database owned by another role only if it may SET ROLE to it, and
    # drops one only if it inherits its owner's rights. The administrator
    # created the login, so it may grant itself both; repeating the grant
    # changes nothing (spike item 4).
    def administer!(login)
      run("GRANT #{login} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE")
    end

    def best_effort(app_id, step)
      yield
    rescue StandardError => e
      @log.call({ "event" => "database_close_step_failed", "app_id" => app_id, "step" => step, "error" => e.class.name })
    end

    def exists?(catalog, column, value)
      !run("SELECT 1 FROM #{catalog} WHERE #{column} = '#{value}'").empty?
    end

    def run(statement)
      @sql.execute(statement)
    end
  end
end
