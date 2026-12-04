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
  #
  # Making, hardening and dropping run under the app's database lease
  # (DatabaseLease; ADR 0035). Every statement that changes the login or
  # the database is fenced: it runs in one transaction with a raise of the
  # login's row in FENCES to the holder's token, and only while that row is
  # not already higher, so a holder that paused and lost the lease runs
  # nothing more, whatever it does next. Two statements cannot run in a
  # transaction and so cannot be fenced: CREATE DATABASE and DROP
  # DATABASE. CREATE DATABASE makes only an empty database, only for a
  # login that is there, and fails when the name is taken. DROP DATABASE
  # names only a database a fenced statement renamed for dropping
  # (CONDEMNED); a live database is never under that name.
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
    # The fence of each login, in the administrator's own database
    # (postgres): the highest lease token whose statement has run. Plain
    # SQL and PL/pgSQL, no extension.
    FENCES = "leverage_database_fences".freeze
    FENCE_TABLE = "CREATE TABLE IF NOT EXISTS #{FENCES} (login name PRIMARY KEY, token bigint NOT NULL)".freeze
    # Raised by a fenced statement whose token is below the login's fence.
    FENCED = "leverage_fenced".freeze

    # A fenced statement found a newer holder's token: nothing ran.
    class Fenced < StandardError; end

    def initialize(data_api, log: ->(_line) {})
      @sql = data_api
      @log = log
    end

    def self.login(app_id)
      raise ArgumentError, "bad app id" unless Ids::APP_ID.match?(app_id)
      "app_#{app_id}"
    end

    # The name a database is renamed to, under the fence, before it is
    # dropped. Never an app's own name, and outside the size read's
    # pattern.
    def self.condemned(app_id)
      "dropping_#{login(app_id)}"
    end

    # The statement, fenced: in one transaction, the login's fence is
    # raised to token, and the statement runs, only while the fence was at
    # most token; otherwise it raises FENCED and nothing changes. A plain
    # SELECT is written as PERFORM, as PL/pgSQL needs.
    def self.fenced(login, token, statement)
      raise ArgumentError, "bad token" unless token.is_a?(Integer) && token.positive?
      raise ArgumentError, "bad statement" if statement.include?("$fence$")
      "DO $fence$ BEGIN INSERT INTO #{FENCES} AS f VALUES ('#{login}', #{token}) ON CONFLICT (login) DO UPDATE SET " \
        "token = EXCLUDED.token WHERE f.token <= EXCLUDED.token; IF NOT FOUND THEN RAISE EXCEPTION '#{FENCED}'; END IF; " \
        "#{statement.sub(/\ASELECT /, "PERFORM ")}; END $fence$"
    end

    # Run first by every holder of the lease, before it reads or decides
    # anything: from now on no statement of an earlier holder runs. A
    # holder whose token a newer one already passed is Fenced.
    def raise_fence!(app_id, token)
      run(FENCE_TABLE)
      run(self.class.fenced(self.class.login(app_id), token, "NULL"))
    rescue StandardError => e
      raise Fenced, e.message if e.message.include?(FENCED)
      raise
    end

    # The whole script under the lease: the login with this password, its
    # database, and their hardening. making: called once, before the first
    # statement that makes anything, when neither the login nor the
    # database is there (the lease records its holder's grant as their
    # maker, DatabaseLease#record_maker).
    def ensure!(app_id, password, lease:, full: false, making: -> {})
      login = self.class.login(app_id)
      verifier = Scram.verifier(password)
      raise ArgumentError, "bad verifier" unless Scram::VERIFIER.match?(verifier)
      limit = full ? 0 : CONNECTION_LIMIT

      role = exists?("pg_roles", "rolname", login)
      making.call unless role || exists?("pg_database", "datname", login)
      if role
        guarded(lease, login, "ALTER ROLE #{login} WITH #{ALTER_OPTIONS} PASSWORD '#{verifier}'")
      else
        guarded(lease, login, "CREATE ROLE #{login} WITH #{ROLE_OPTIONS} CONNECTION LIMIT #{limit} PASSWORD '#{verifier}'")
      end
      guarded(lease, login, administer(login))
      unless exists?("pg_database", "datname", login)
        lease.check!
        run("CREATE DATABASE #{login} OWNER #{login}")
      end
      guarded(lease, login, "REVOKE ALL ON DATABASE #{login} FROM PUBLIC")
      guarded(lease, login, "REVOKE CONNECT ON DATABASE postgres FROM PUBLIC")
      guarded(lease, login, "REVOKE CONNECT ON DATABASE template1 FROM PUBLIC")
      SETTINGS.each { |name, value| guarded(lease, login, "ALTER ROLE #{login} SET #{name} = '#{value}'") }
      full ? close!(app_id, lease: lease) : open!(app_id, lease: lease)
    end

    # Under the lease: no new session of the login, the open ones ended,
    # the database renamed for dropping (all fenced), then dropped under
    # that name, then the login. A rename that went through before a stop
    # is dropped by the next drop of the app, or the next settling of a
    # Waive (drop_condemned!).
    def drop!(app_id, lease:)
      login = self.class.login(app_id)
      condemned = drop_condemned!(app_id, lease: lease)
      role = exists?("pg_roles", "rolname", login)
      guarded(lease, login, administer(login)) if role
      if exists?("pg_database", "datname", login)
        guarded(lease, login, "ALTER ROLE #{login} CONNECTION LIMIT 0") if role
        guarded(lease, login, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{login}'")
        guarded(lease, login, "ALTER DATABASE #{login} RENAME TO #{condemned}")
      end
      lease.check!
      run("DROP DATABASE IF EXISTS #{condemned} WITH (FORCE)")
      guarded(lease, login, "DROP ROLE IF EXISTS #{login}")
    end

    # Under the lease: a database a stopped drop renamed for dropping goes.
    # Only a drop renames to that name, so it is never an app's database.
    # Returns the name.
    def drop_condemned!(app_id, lease:)
      condemned = self.class.condemned(app_id)
      return condemned unless exists?("pg_database", "datname", condemned)
      lease.check!
      run("DROP DATABASE IF EXISTS #{condemned} WITH (FORCE)")
      condemned
    end

    # Over the size cap (HA-12): no new connection, then every session of
    # the login ended. Both are required. Read-only and the revoke follow,
    # best effort. Fenced when run under a lease (ensure!); the hourly
    # figures run it without one (Jobs#database_limit).
    def close!(app_id, lease: nil)
      login = self.class.login(app_id)
      guarded(lease, login, "ALTER ROLE #{login} CONNECTION LIMIT 0")
      guarded(lease, login, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'")
      best_effort(app_id, "read_only") { guarded(lease, login, "ALTER DATABASE #{login} SET default_transaction_read_only = on") }
      best_effort(app_id, "revoke") { guarded(lease, login, "REVOKE #{WRITE_PRIVILEGES} ON DATABASE #{login} FROM #{login}") }
    end

    # Under the cap again: the login may connect and write. The grant and
    # the reset are best effort; the connection limit comes last and is
    # required.
    def open!(app_id, lease: nil)
      login = self.class.login(app_id)
      best_effort(app_id, "grant") { guarded(lease, login, "GRANT #{WRITE_PRIVILEGES} ON DATABASE #{login} TO #{login}") }
      best_effort(app_id, "reset_read_only") { guarded(lease, login, "ALTER DATABASE #{login} RESET default_transaction_read_only") }
      guarded(lease, login, "ALTER ROLE #{login} CONNECTION LIMIT #{CONNECTION_LIMIT}")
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
    def administer(login)
      "GRANT #{login} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE"
    end

    # Under a lease: the lease renewed and checked, then the statement
    # fenced with its token. Fenced or Lost when the lease is no longer
    # this holder's. Without one (the hourly figures), the statement alone.
    def guarded(lease, login, statement)
      return run(statement) unless lease
      lease.check!
      run(self.class.fenced(login, lease.token, statement))
    rescue StandardError => e
      raise Fenced, e.message if lease && e.message.include?(FENCED)
      raise
    end

    def best_effort(app_id, step)
      yield
    rescue Fenced, DatabaseLease::Lost
      raise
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
