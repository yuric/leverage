require "timeout"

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
  # session (SET). The timeouts are on the role, which a login may also
  # change for itself, so neither is relied on alone: once a run the database
  # guard sets both again on every app login (reassert_timeouts!), and
  # in each pass it ends any statement that runs past the statement
  # timeout and any session idle past the idle timeout, each with a
  # margin (end_long_statements!; Jobs#database_guard). At the size cap the
  # database is closed: its connection limit goes to 0 and every session of
  # the login is ended. Those two steps are required. Making the database
  # read-only and revoking the login's write privileges are best effort,
  # because the login owns the database and may override both with SET or
  # as its owner; a failure of either is logged, not raised. The database
  # stays closed until the figures see it under the cap again. Whether it
  # is closed is read from the cluster (the login's connection limit,
  # limit), never taken from a record alone.
  #
  # Making, hardening and dropping run under the app's database lease
  # (DatabaseLease; ADR 0035). Every statement that changes the login or
  # the database is fenced: it runs in one transaction with a raise of the
  # login's row in FENCES to the holder's token, and only while that row is
  # not already higher, so a holder that paused and lost the lease runs
  # nothing more, whatever it does next. Two statements cannot run in a
  # transaction and so cannot be fenced: CREATE DATABASE and DROP
  # DATABASE. Neither ever names the app's database. CREATE DATABASE makes
  # a sealed database (no connection allowed) that the administrator
  # owns, under a name of the holder's own attempt (unpublished). One
  # fenced transaction publishes it: it takes the app's name and the
  # login becomes its owner, both or neither. So a stale CREATE makes
  # only a database the login has no right over, that no one can reach
  # and no one can publish; the next holder drops it, and so does the
  # minute guard, whether or not a deploy ever comes (leftover_apps,
  # Jobs#reap_database_leftovers). DROP DATABASE names only a database a
  # fenced statement renamed for dropping (condemned), or an unpublished
  # one.
  class AppDatabase
    CONNECTION_LIMIT = 5
    SIZE_LIMIT = 1024**3
    STATEMENT_SECONDS = 25
    # The guard ends a statement this long after it started: the timeout
    # and a margin, so a statement the timeout ends is not counted twice.
    GUARD_SECONDS = STATEMENT_SECONDS + 5
    IDLE_SECONDS = 60
    # The guard ends a session idle this long: the idle timeout and a
    # margin, so a session the timeout ends is not ended twice.
    IDLE_GUARD_SECONDS = IDLE_SECONDS + 10
    SETTINGS = { "idle_session_timeout" => "#{IDLE_SECONDS}s", "statement_timeout" => "#{STATEMENT_SECONDS}s",
                 "temp_file_limit" => "256MB" }.freeze
    # The two timeouts the guard sets again on every app login, once a
    # run, in one statement (reassert_timeouts!): on the login itself, and
    # removed where either was set for the login in one database only,
    # which would take precedence over the login's own. Only a login whose
    # own settings do not already hold both values (as setconfig keeps
    # them) is changed, and only a per-database row that holds either
    # one, so an awake minute rewrites no catalog row needlessly. Each
    # login is a subtransaction of its own that waits at most a second for
    # a lock, so a login it cannot change now (dropped meanwhile, or its
    # row held by another session, such as a deploy's) is passed over with
    # a notice and the others are still set. The next run tries it again.
    # If the database cancels the statement itself (its own statement
    # timeout, for one), the whole reset rolls back and the next run
    # tries again.
    TIMEOUTS = %w[idle_session_timeout statement_timeout].freeze
    TIMEOUTS_AGAIN = (
      "DO $timeouts$ DECLARE app_login name; app_database name; BEGIN " \
      "SET LOCAL lock_timeout = '1s'; " \
      "FOR app_login IN SELECT r.rolname FROM pg_roles r WHERE r.rolname LIKE 'app\\_%' " \
      "AND NOT EXISTS (SELECT 1 FROM pg_db_role_setting s WHERE s.setrole = r.oid AND s.setdatabase = 0 " \
      "AND s.setconfig @> ARRAY[#{TIMEOUTS.map { |name| "'#{name}=#{SETTINGS.fetch(name)}'" }.join(", ")}]) LOOP BEGIN " \
      "#{TIMEOUTS.map { |name| "EXECUTE format('ALTER ROLE %I SET #{name} = %L', app_login, '#{SETTINGS.fetch(name)}'); " }.join}" \
      "EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'timeouts of % not set: %', app_login, SQLSTATE; END; END LOOP; " \
      "FOR app_login, app_database IN SELECT r.rolname, d.datname FROM pg_db_role_setting s " \
      "JOIN pg_roles r ON r.oid = s.setrole JOIN pg_database d ON d.oid = s.setdatabase " \
      "WHERE r.rolname LIKE 'app\\_%' AND EXISTS (SELECT 1 FROM unnest(s.setconfig) c " \
      "WHERE split_part(c, '=', 1) IN (#{TIMEOUTS.map { |name| "'#{name}'" }.join(", ")})) LOOP BEGIN " \
      "#{TIMEOUTS.map { |name| "EXECUTE format('ALTER ROLE %I IN DATABASE %I RESET #{name}', app_login, app_database); " }.join}" \
      "EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'timeouts of % in % not reset: %', app_login, app_database, SQLSTATE; " \
      "END; END LOOP; END $timeouts$"
    ).freeze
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
      "#{CONDEMNED}#{login(app_id)}"
    end

    CONDEMNED = "dropping_".freeze

    # The name a holder makes the database under, sealed, before a fenced
    # rename publishes it (ensure!): its own token's. Never an app's own
    # name, and outside the size read's pattern.
    def self.unpublished(app_id, token)
      raise ArgumentError, "bad token" unless token.is_a?(Integer) && token.positive?
      "#{UNPUBLISHED}#{login(app_id)}_#{token}"
    end

    UNPUBLISHED = "making_".freeze

    # A database no one may connect to, the administrator's own until it
    # is published (ensure!).
    def self.create_sealed(name)
      "CREATE DATABASE #{name} ALLOW_CONNECTIONS false"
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
    # time_left: for a holder with a deadline (DatabaseLease.hold), the
    # seconds it may still spend; each statement is given what it says
    # when the statement begins, and none begins with too little
    # (Timeout::Error).
    def raise_fence!(app_id, token, time_left: nil)
      fence_table!(time_left)
      run(self.class.fenced(self.class.login(app_id), token, "NULL"), timeout: bounded(time_left))
    rescue StandardError => e
      raise Fenced, e.message if e.message.include?(FENCED)
      raise
    end

    # The fence table, shared by every app and made by whichever holder
    # comes first. Two holders of different apps' leases that make it at
    # once can meet in PostgreSQL's catalog, and one fails though the
    # table is then there: a failure with the table there is no failure.
    # A statement cut off at its deadline is a failure. Both statements
    # keep to time_left (bounded).
    def fence_table!(time_left = nil)
      run(FENCE_TABLE, timeout: bounded(time_left))
    rescue Timeout::Error
      raise
    rescue StandardError
      raise unless exists?("pg_tables", "tablename", FENCES, timeout: bounded(time_left))
    end

    # The whole script under the lease: the login with this password, its
    # database, and their hardening. making: called with :login or
    # :database before the first statement that makes it, when it is not
    # there (the lease records its holder's grant as that one's maker,
    # DatabaseLease#record_maker).
    #
    # The database is made sealed under this holder's own name
    # (unpublished), the administrator's, hardened, and published under
    # the app's name as the login's in one fenced transaction; only then
    # may anyone connect. Databases an earlier holder made and never
    # published go first. Whether it is closed at the size cap follows
    # its size as read now, whatever was recorded: a database just made is
    # open. Returns whether it is closed.
    def ensure!(app_id, password, lease:, making: ->(_resource) {})
      login = self.class.login(app_id)
      verifier = Scram.verifier(password)
      raise ArgumentError, "bad verifier" unless Scram::VERIFIER.match?(verifier)

      drop_unpublished!(app_id, lease: lease)
      role = exists?("pg_roles", "rolname", login)
      database = exists?("pg_database", "datname", login)
      full = database && size(app_id).to_i > SIZE_LIMIT
      if role
        guarded(lease, login, "ALTER ROLE #{login} WITH #{ALTER_OPTIONS} PASSWORD '#{verifier}'")
      else
        making.call(:login)
        guarded(lease, login, "CREATE ROLE #{login} WITH #{ROLE_OPTIONS} CONNECTION LIMIT #{full ? 0 : CONNECTION_LIMIT} " \
                              "PASSWORD '#{verifier}'")
      end
      guarded(lease, login, administer(login))
      publish!(app_id, lease, making) unless database
      guarded(lease, login, "REVOKE ALL ON DATABASE #{login} FROM PUBLIC")
      guarded(lease, login, "REVOKE CONNECT ON DATABASE postgres FROM PUBLIC")
      guarded(lease, login, "REVOKE CONNECT ON DATABASE template1 FROM PUBLIC")
      SETTINGS.each { |name, value| guarded(lease, login, "ALTER ROLE #{login} SET #{name} = '#{value}'") }
      guarded(lease, login, "ALTER DATABASE #{login} ALLOW_CONNECTIONS true")
      full ? close!(app_id, lease: lease) : open!(app_id, lease: lease)
      full
    end

    # Under the lease: no new session of the login, the open ones ended,
    # the database renamed for dropping (all fenced), then dropped under
    # that name, then the login. What a stopped drop or an unpublished
    # making left goes too (drop_leftovers!).
    def drop!(app_id, lease:)
      drop_database!(app_id, lease: lease)
      drop_login!(app_id, lease: lease)
    end

    # Under the lease: the database alone, as drop! takes it.
    def drop_database!(app_id, lease:)
      login = self.class.login(app_id)
      condemned = drop_leftovers!(app_id, lease: lease)
      return unless exists?("pg_database", "datname", login)
      role = exists?("pg_roles", "rolname", login)
      guarded(lease, login, administer(login)) if role
      guarded(lease, login, "ALTER ROLE #{login} CONNECTION LIMIT 0") if role
      guarded(lease, login, "ALTER DATABASE #{login} ALLOW_CONNECTIONS false")
      guarded(lease, login, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '#{login}'")
      guarded(lease, login, "ALTER DATABASE #{login} RENAME TO #{condemned}")
      lease.check!
      run("DROP DATABASE IF EXISTS #{condemned} WITH (FORCE)")
    end

    # Under the lease: the login alone, once it owns no database (a role
    # that owns one cannot be dropped).
    def drop_login!(app_id, lease:)
      guarded(lease, self.class.login(app_id), "DROP ROLE IF EXISTS #{self.class.login(app_id)}")
    end

    # Under the lease: a database a stopped drop renamed for dropping, and
    # every database a holder made and never published, go. Only a drop
    # renames to the one name and only a making makes the others, so none
    # is ever an app's database. Returns the condemned name.
    #
    # time_left: for a caller with a deadline (the minute guard), the
    # seconds it may still give a drop. It is asked after the lease is
    # renewed, before each drop, and the drop is given only that long
    # (bounded_drop!); with too little left, nothing more is dropped and
    # nil is returned. The catalog reads keep to it too: each is given
    # what is left, and none begins with too little.
    def drop_leftovers!(app_id, lease:, time_left: nil)
      condemned = self.class.condemned(app_id)
      return nil if (seconds = time_for(time_left)) == false
      return nil if exists?("pg_database", "datname", condemned, timeout: seconds) && !bounded_drop!(condemned, lease, time_left)
      drop_unpublished!(app_id, lease: lease, time_left: time_left) ? condemned : nil
    end

    # Over the size cap (HA-12): no new connection, then every session of
    # the login ended. Both are required. Read-only and the revoke follow,
    # best effort. Always under the lease, fenced: a deploy's (ensure!),
    # or the guard's and the figures' (Jobs#limit_under_lease).
    def close!(app_id, lease:)
      login = self.class.login(app_id)
      guarded(lease, login, "ALTER ROLE #{login} CONNECTION LIMIT 0")
      guarded(lease, login, "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '#{login}'")
      best_effort(app_id, "read_only") { guarded(lease, login, "ALTER DATABASE #{login} SET default_transaction_read_only = on") }
      best_effort(app_id, "revoke") { guarded(lease, login, "REVOKE #{WRITE_PRIVILEGES} ON DATABASE #{login} FROM #{login}") }
    end

    # Under the cap again: the login may connect and write. The grant and
    # the reset are best effort; the connection limit comes last and is
    # required.
    def open!(app_id, lease:)
      login = self.class.login(app_id)
      best_effort(app_id, "grant") { guarded(lease, login, "GRANT #{WRITE_PRIVILEGES} ON DATABASE #{login} TO #{login}") }
      best_effort(app_id, "reset_read_only") { guarded(lease, login, "ALTER DATABASE #{login} RESET default_transaction_read_only") }
      guarded(lease, login, "ALTER ROLE #{login} CONNECTION LIMIT #{CONNECTION_LIMIT}")
    end

    # The login's connection limit as the cluster holds it: 0 once the
    # database was closed at the size cap (close!) or is being dropped,
    # nil when the login is not there.
    def limit(app_id)
      run("SELECT rolconnlimit FROM pg_roles WHERE rolname = '#{self.class.login(app_id)}'").first&.first&.then { |value| Integer(value) }
    end

    # {app_id => connection limit} for every app login.
    def limits
      run("SELECT rolname, rolconnlimit FROM pg_roles WHERE rolname LIKE 'app\\_%'")
        .to_h { |(name, value)| [name.delete_prefix("app_"), Integer(value)] }
    end

    # How many sessions the app's login holds now. A database closed at
    # the size cap must have none: the connection limit stops new ones
    # only (close!).
    def sessions(app_id)
      Integer(run("SELECT count(*) FROM pg_stat_activity WHERE usename = '#{self.class.login(app_id)}'").first&.first || 0)
    end

    # {app_id => sessions} for every app login that holds any.
    def session_counts
      run("SELECT usename, count(*) FROM pg_stat_activity WHERE usename LIKE 'app\\_%' GROUP BY usename")
        .to_h { |(name, count)| [name.delete_prefix("app_"), Integer(count)] }
    end

    # The apps with a database a stopped drop renamed, or one a holder
    # made and never published: what drop_leftovers! takes. timeout: the
    # seconds the read may take, for a caller with a deadline.
    def leftover_apps(timeout: nil)
      run("SELECT datname FROM pg_database WHERE datname LIKE 'making\\_app\\_%' OR datname LIKE 'dropping\\_app\\_%'",
          timeout: timeout)
        .filter_map { |(name)| name[/\A(?:#{UNPUBLISHED}|#{CONDEMNED})app_([a-z0-9]+)(?:_\d+)?\z/, 1] }
        .select { |app_id| Ids::APP_ID.match?(app_id) }.uniq
    end

    # Whether the app's database is there, under its own name.
    def database?(app_id)
      exists?("pg_database", "datname", self.class.login(app_id))
    end

    # The size of the app's database in bytes, nil when it is not there.
    def size(app_id)
      login = self.class.login(app_id)
      run("SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname = '#{login}'").first&.last&.then { |bytes| Integer(bytes) }
    end

    # {app_id => bytes} for every app database.
    def sizes
      run("SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname LIKE 'app\\_%'")
        .to_h { |(name, bytes)| [name.delete_prefix("app_"), Integer(bytes)] }
    end

    # Ends any app statement running past the statement timeout, and any
    # app session idle past the idle timeout, each with its margin, in one
    # statement: the login could have turned either timeout off (ADR 0030,
    # Database). Returns how many sessions were ended.
    def end_long_statements!
      run("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename LIKE 'app\\_%' " \
          "AND ((state <> 'idle' AND now() - query_start > interval '#{GUARD_SECONDS} seconds') " \
          "OR (state = 'idle' AND now() - state_change > interval '#{IDLE_GUARD_SECONDS} seconds'))").length
    end

    # Both timeouts set again on every app login (TIMEOUTS_AGAIN). Not
    # under a lease: it changes neither a login's existence nor its
    # connection limit, and sets only what every deploy sets (ensure!).
    # timeout: the seconds it may take, for a caller with a deadline.
    def reassert_timeouts!(timeout: nil)
      run(TIMEOUTS_AGAIN, timeout: timeout)
    end

    private

    # Under the lease, when the app's database is not there: its maker
    # recorded, and the mark of a CREATE DATABASE that may still land
    # (DatabaseLease#making); then it is made sealed under this holder's
    # own name, the administrator's, made private, and published in one
    # fenced transaction that gives it the app's name and makes the login
    # its owner. A holder that lost the lease meanwhile publishes nothing,
    # and what it made is never the login's.
    def publish!(app_id, lease, making)
      login = self.class.login(app_id)
      unpublished = self.class.unpublished(app_id, lease.token)
      making.call(:database)
      lease.making do
        lease.check!
        run(self.class.create_sealed(unpublished))
      end
      guarded(lease, login, "REVOKE ALL ON DATABASE #{unpublished} FROM PUBLIC")
      guarded(lease, login, "ALTER DATABASE #{unpublished} RENAME TO #{login}; ALTER DATABASE #{login} OWNER TO #{login}")
    end

    # Under the lease: every database an earlier holder of the app's lease
    # made and never published. Their CREATE was sent before this holder
    # raised the fence, so none of them can be published any more.
    def drop_unpublished!(app_id, lease:, time_left: nil)
      prefix = "#{UNPUBLISHED}#{self.class.login(app_id)}_"
      return false if (seconds = time_for(time_left)) == false
      run("SELECT datname FROM pg_database WHERE starts_with(datname, '#{prefix}')", timeout: seconds).each do |(name)|
        next unless name.match?(/\A#{prefix}\d+\z/) && name != self.class.unpublished(app_id, lease.token)
        return false unless bounded_drop!(name, lease, time_left)
      end
      true
    end

    # The shortest time a drop, or any statement with a deadline, is
    # begun with: a second to connect and one to read
    # (AwsAdapters::DataApi#execute with a timeout).
    SHORTEST_DROP = 2

    # Whether seconds are enough to begin a statement with a deadline
    # (nil: no deadline).
    def self.enough_time?(seconds)
      seconds.nil? || seconds >= SHORTEST_DROP
    end

    # Under the lease, renewed first, which may itself take time: a
    # leftover database dropped, given no more than what time_left says
    # is left when asked after the renewal, and only when that is enough.
    # The time is asked before the renewal too, so no lease is renewed
    # for a drop that may no longer begin. Whether it was sent.
    def bounded_drop!(name, lease, time_left)
      return false unless self.class.enough_time?(time_left&.call)
      lease.check!
      seconds = time_left&.call
      return false unless self.class.enough_time?(seconds)
      run("DROP DATABASE IF EXISTS #{name} WITH (FORCE)", timeout: seconds)
      true
    end

    # On PostgreSQL 16 and later a role that is not a superuser makes a
    # database owned by another role only if it may SET ROLE to it, and
    # drops one only if it inherits its owner's rights. The administrator
    # created the login, so it may grant itself both; repeating the grant
    # changes nothing (spike item 4).
    def administer(login)
      "GRANT #{login} TO CURRENT_USER WITH INHERIT TRUE, SET TRUE"
    end

    # Under the lease: the lease renewed and checked, then the statement
    # fenced with its token. Fenced or Lost when the lease is no longer
    # this holder's.
    def guarded(lease, login, statement)
      lease.check!
      run(self.class.fenced(login, lease.token, statement))
    rescue StandardError => e
      raise Fenced, e.message if e.message.include?(FENCED)
      raise
    end

    def best_effort(app_id, step)
      yield
    rescue Fenced, DatabaseLease::Lost
      raise
    rescue StandardError => e
      @log.call({ "event" => "database_close_step_failed", "app_id" => app_id, "step" => step, "error" => e.class.name })
    end

    def exists?(catalog, column, value, timeout: nil)
      !run("SELECT 1 FROM #{catalog} WHERE #{column} = '#{value}'", timeout: timeout).empty?
    end

    # The timeout of a statement under time_left (nil: none); Timeout::Error
    # when too little is left to begin it.
    def bounded(time_left)
      return nil unless time_left
      seconds = time_left.call
      raise Timeout::Error, "no time left to begin the statement" unless self.class.enough_time?(seconds)
      seconds
    end

    # As bounded, but false rather than Timeout::Error when too little is
    # left, for a caller that then stops; nil with no deadline.
    def time_for(time_left)
      return nil unless time_left
      seconds = time_left.call
      self.class.enough_time?(seconds) ? seconds : false
    end

    # timeout: the seconds the statement may take at most, for a caller
    # with a deadline; nil for the client's own.
    def run(statement, timeout: nil)
      timeout ? @sql.execute(statement, timeout: timeout) : @sql.execute(statement)
    end
  end
end
