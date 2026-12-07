require "digest"
require_relative "runtime_handoff"
require "open3"
require "pg"

module Leverage
  # The daily backup and the maintainer's restore (milestone 3 plan §2.5,
  # HB-1 to HB-8; PRD L829, L921).
  #
  # The database is the one this program is configured for, read from
  # ActiveRecord::Base.connection_db_config without opening a connection:
  # DATABASE_URL names no database, so no PostgreSQL tool is ever handed
  # it. Its host, port, user and name go to the tools as arguments, and its
  # password only in PGPASSWORD, never in an argument (Target).
  #
  # A backup (bin/backup) runs pg_dump in custom format, with no grant
  # (--no-privileges), into leverage-<UTC time>.dump.partial, opened with mode 0600,
  # renames the finished file to .dump, writes one backup_runs row for it
  # and, in the daily run only (bin/backup --once never prunes), prunes: only
  # the files this database's rows name, beyond the newest KEEP, each with
  # its row. A file no row names, as a before-upgrade-*.dump, is never
  # touched. A failed
  # dump removes its partial file, writes no row and logs one line naming
  # the folder; the loop tries again at its next look.
  #
  # A restore (bin/restore) makes the database again from a dump: it
  # refuses a database whose events table holds a row unless replace is
  # given, checks that pg_restore can read the dump's list, creates a
  # staging database beside it, runs pg_restore into that (the tables
  # and rows first, then, once every restored event's transaction id is
  # set to 0, the indexes and triggers) with no
  # --create and no --clean, and with --no-owner (pg_dump ignores
  # --no-owner for an archive format, so the dump keeps each object's
  # owner and the restore drops it: a new cluster may lack that role),
  # runs there the migrations the dump has not seen (a dump carries the
  # schema of the day it was made, and the replay test reads today's; a
  # dump that names a migration this version does not have is refused),
  # ends every bearer token the dump holds (end_bearer_tokens!), gives the
  # roles their rights again
  # (db:grants: a dump of one database holds no role) and runs
  # leverage:verify_log there. Runtime staging requires an unused destination
  # and a dump whose migrations are this version's or the earliest of them,
  # clears backup history and publishes by rename.
  # For an ordinary restore, only then does the staging database take the
  # database's name, in one transaction that also renames the database to
  # <database>_before_restore_<hex>, and only after that commits is the
  # set-aside copy dropped. So a dump that cannot be restored leaves the
  # database as it was, and a database has the name at every moment. A
  # run that was killed part way leaves a set-aside or staging copy, which
  # the next ordinary run clears up first (recover_interrupted!). One
  # path, whatever was there before.
  module Backup
    # bin/backup looks when it starts and then every 15 minutes (HB-3);
    # while the database holds no workspace it makes no dump and looks
    # again every 30 seconds, so the first dump follows the owner's sign-up.
    LOOK_EVERY = 15 * 60
    EMPTY_LOOK_EVERY = 30
    EMPTY_LINE = "The database holds no workspace yet: no dump until the owner signs up.".freeze
    EVERY_HOURS = 24
    KEEP = 14
    FOLDER = "/backups".freeze
    LOG = "leverage.backup".freeze
    # The only names a backup writes, and so the only files pruning removes.
    # A dump taken by bin/backup --once has -once before the extension. It
    # has a row like any dump and is pruned with the others, but it does not
    # make the daily backup wait (due?) nor count for the daily backup's
    # health (daily_rows).
    ONCE_MARK = "-once".freeze
    NAME = /\Aleverage-\d{8}T\d{9}Z(?:#{ONCE_MARK})?\.dump\z/
    PARTIAL = ".partial".freeze
    MAINTENANCE_DATABASE = "postgres".freeze
    DUMP_FLAGS = %w[--format=custom --no-owner --no-privileges].freeze
    RESTORE_FLAGS = %w[--no-owner --no-privileges --exit-on-error].freeze
    # A restore is made into <database>_restore_staging_<hex> first, and
    # takes the database's name only once it has passed the replay test.
    STAGING = "_restore_staging_".freeze
    # The staging name of earlier builds, which dropped the database before
    # the rename: such a copy may be the only one left, so it is dropped
    # only when the database under the name holds every event it holds
    # (recover_interrupted!).
    EARLIER_STAGING = "_restoring_".freeze
    # While the restored copy takes the database's name, the database is
    # renamed <database>_before_restore_<hex>, and dropped after.
    SET_ASIDE = "_before_restore_".freeze
    # The comment a set-aside copy takes once its swap is known to have
    # committed. Only such a copy is dropped by a later run beside the
    # database: an unmarked one may be the earlier database of a swap
    # whose outcome was never confirmed (replace_with).
    CONFIRMED_ASIDE = "leverage: set aside by a restore whose swap committed".freeze
    # The longest a restore waits, in seconds, for the server session of a
    # swap whose connection failed to end before it looks at the outcome.
    SWAP_SETTLE = 10
    # The longest a statement comparing an earlier copy's events may run,
    # in seconds.
    DIGEST_TIMEOUT = 20
    # The longest the earlier copies are checked for in one run, in
    # seconds: no comparison runs past it, and a copy not checked in time
    # is kept until the next run.
    EARLIER_COPIES_BUDGET = 60
    OUT_OF_TIME = "it was not checked this time, as the clean-up ran out of time".freeze

    class Failed < StandardError; end
    # The clean-up of earlier copies ran past its budget.
    class OutOfTime < StandardError; end
    # A restore that would replace a log, without replace.
    class Refused < Failed; end
    # The swap could not rename a database another session is connected to.
    class InUse < Failed; end

    # Where a PostgreSQL tool connects. The password is never in an
    # argument, and never in inspect.
    Target = Data.define(:host, :port, :username, :password, :database) do
      def self.current(db_config = ActiveRecord::Base.connection_db_config)
        hash = db_config.configuration_hash
        new(host: hash[:host], port: hash[:port], username: hash[:username], password: hash[:password],
          database: hash[:database])
      end

      # The child's environment: the password, and no default database a
      # tool could fall back on.
      def env = { "PGPASSWORD" => password.to_s, "PGDATABASE" => nil, "PGSERVICE" => nil }

      def connection_args
        { "--host" => host, "--port" => port, "--username" => username }
          .reject { |_flag, value| value.to_s.empty? }.flat_map { |flag, value| [ flag, value.to_s ] }
      end

      def inspect = "#<Leverage::Backup::Target #{username}@#{host}:#{port}/#{database}>"
      alias_method :to_s, :inspect
    end

    SPAWN = ->(env, argv, **redirects) { Process.spawn(env, *argv, **redirects) }

    module_function

    # Before public-server startup, do not let db:prepare touch an unknown
    # schema. For an upgrade, keep a separate, private dump outside daily
    # pruning and prove it restores and replays with this candidate first.
    def prepare_public_upgrade!(folder: FOLDER, target: Target.current, spawner: SPAWN)
      ReleasePermit.check!
      marker = File.join(folder, ".incompatible-#{ReleasePermit::BUILD}")
      return FileUtils.rm_f(marker) unless database_exists?(target)

      clear_leftover_copies(target, spawner: spawner)
      connected_to(target) do
        begin
          pending = pending_public_upgrade?
        rescue Refused
          File.write(marker, "Open this workspace with a compatible newer release.\n", perm: 0o600)
          raise
        end
        FileUtils.rm_f(marker)
        return unless pending

        # Preserve the first verified pre-upgrade archive. If the live upgrade
        # fails and is retried, replace only the retry file, after proving it.
        schema = ActiveRecord::Base.connection_pool.migration_context.get_all_versions.sort.join("-")
        prefix = "before-upgrade-#{ReleasePermit::BUILD}-#{Digest::SHA256.hexdigest(schema)[0, 12]}"
        path = File.join(folder, "#{prefix}.dump")
        path = File.join(folder, "#{prefix}-retry.dump") if File.exist?(path)
        partial = "#{path}.#{SecureRandom.hex(4)}#{PARTIAL}"
        staging = staging_target(target)
        begin
          dump(target, partial, spawner)
          File.chmod(0o600, partial)
          restore_into(staging, partial, nil, spawner)
          verified_staging = true
          File.rename(partial, path)
        ensure
          remove_quietly(partial)
          drop_quietly(staging, spawner) if verified_staging
        end
        ReleasePermit.check!
        migrate!
      end
    end

    # Before startup, drops what earlier restores and upgrades left beside
    # the database, as bin/restore does first (recover_interrupted!), and
    # says on standard error what it dropped and what it kept. Builds whose
    # PostgreSQL had no dropdb left the staging copy of every upgrade. Only
    # earlier builds' copies are looked at: what this build's restores
    # leave is bin/restore's to clear. A failure here is reported and never
    # stops the start.
    def clear_leftover_copies(target, spawner: SPAWN)
      changed, kept = recover_interrupted!(target, spawner, earlier_only: true)
      changed.each { |line| warn "#{LOG} #{line}" }
      kept.each { |line| warn "#{LOG} #{line}" }
    rescue Failed => error
      warn "#{LOG} clean-up of earlier copies failed: #{error.message}"
    end

    # A Docker restart bypasses the Mac preflight. Only a new database or a
    # schema already checked and upgraded by the backup service may start.
    def require_public_schema!
      return unless database_exists?(Target.current)

      raise Refused, "Restart Leverage to verify a backup before upgrading this workspace" if pending_public_upgrade?
    end

    def pending_public_upgrade?
      pool = ActiveRecord::Base.connection_pool
      context = pool.migration_context
      known = context.migrations.map(&:version)
      versions = context.get_all_versions
      if (versions - known).any? || (versions.empty? && pool.with_connection { |db| db.tables.any? })
        raise Refused, "This workspace has a schema that this release does not recognize"
      end
      versions.any? && (known - versions).any?
    end

    # The rows of the daily backup: every row but a one-off dump's.
    def daily_rows = BackupRun.where.not("file_name LIKE ?", "%#{ONCE_MARK}.dump")

    # Whether the database holds something to keep and no daily backup_runs row
    # is newer than every_hours, by the database's clock. A database with
    # no workspace (a new one, as after the volume was lost) is never
    # dumped: its dump would become the newest file in the folder, beside
    # the dumps of the log that was lost.
    def due?(every_hours: EVERY_HOURS)
      !empty? && !daily_rows.where("ran_at > ?", database_now - every_hours.to_f.hours).exists?
    end

    # Whether the database holds no workspace yet: no owner has signed up.
    def empty? = !Workspace.exists?

    # One backup. Returns its BackupRun, or nil when it failed (logged).
    def run(folder: FOLDER, keep: KEEP, target: nil, spawner: SPAWN, log: nil)
      run!(folder: folder, keep: keep, target: target, spawner: spawner)
    rescue Failed => error
      (log || method(:log_error)).call("#{LOG} failed folder=#{folder} reason=#{error.message.inspect}")
      nil
    end

    # One backup. Returns its BackupRun, or raises Failed with nothing left
    # behind: no partial file, no row. pg_dump writes a temporary file of
    # this invocation alone (unique name, mode 0600), and the finished file
    # is published under its final name with link(2), which refuses an
    # existing destination: a dump already there is never overwritten (that
    # backup fails), a reader never sees an unfinished .dump, a killed run
    # leaves no .dump, and an invocation removes only the file it made. The
    # daily run prunes (to the newest keep of all rows, a one-off dump's
    # included). A one-off dump (bin/backup --once) is named with -once
    # before the extension, only so that it does not postpone the daily run
    # (due?); it never prunes.
    def run!(folder: FOLDER, keep: KEEP, target: nil, spawner: SPAWN, once: false)
      target ||= Target.current
      at = database_now
      name = "leverage-#{at.utc.strftime("%Y%m%dT%H%M%S%LZ")}#{ONCE_MARK if once}.dump"
      path = File.join(folder, name)
      partial = File.join(folder, "#{name.delete_suffix(".dump")}.#{SecureRandom.hex(6)}.dump#{PARTIAL}")
      dump(target, partial, spawner)
      File.chmod(0o600, partial)
      File.link(partial, path)
      File.delete(partial)
      record(path, name, at).tap { prune(folder, keep: keep) unless once }
    rescue SystemCallError => error
      raise Failed, "#{error.class.name.demodulize}: #{error.message}"
    ensure
      remove_quietly(partial) if partial
    end

    # Removes the files of the rows beyond the newest keep, one-off dumps
    # included, each with its row. A row whose file cannot be removed is
    # kept, to be tried again. Returns the file names removed.
    def prune(folder, keep: KEEP)
      BackupRun.order(ran_at: :desc, id: :desc).offset(keep).filter_map do |row|
        path = File.join(folder, row.file_name)
        begin
          File.delete(path) if NAME.match?(row.file_name) && File.file?(path)
        rescue SystemCallError => error
          log_error("#{LOG} prune folder=#{folder} file=#{row.file_name} reason=#{error.message.inspect}")
          next
        end
        row.delete
        row.file_name
      end
    end

    # bin/backup: a look when it starts and then every look_every seconds
    # (every EMPTY_LOOK_EVERY while the database holds no workspace), until
    # stop answers true; a backup at each look where one is due. say is
    # told EMPTY_LINE once while the database holds no workspace. A
    # look that fails is logged and the next one runs on time. The sleeper,
    # stop and the module are parameters, so the loop is tested without
    # waiting.
    def run_loop(folder: FOLDER, keep: KEEP, every_hours: EVERY_HOURS, look_every: LOOK_EVERY, stop: -> { false },
                 sleeper: nil, log: nil, say: nil, backup: self)
      log ||= method(:log_error)
      sleeper ||= ->(seconds) { pause(seconds, stop) }
      said = false
      until stop.call
        wait = look_every
        begin
          if backup.empty?
            wait = [ EMPTY_LOOK_EVERY, look_every ].min
            say&.call(EMPTY_LINE) unless said
            said = true
          elsif backup.due?(every_hours: every_hours)
            backup.run(folder: folder, keep: keep, log: log)
          end
        rescue StandardError => error
          log.call("#{LOG} look failed folder=#{folder} error=#{error.class} message=#{error.message.inspect}")
        end
        sleeper.call(wait) unless stop.call
      end
    end

    # bin/restore. Raises Refused over a log without replace, Failed when a
    # step fails; returns the target restored. workspace_id limits the
    # replay test to one workspace (tests); the maintainer's restore checks
    # them all.
    def restore(file, replace: false, stage_runtime: false, source_checkpoint: nil, stage_receipt: nil, target: nil, workspace_id: nil, spawner: SPAWN)
      target ||= Target.current
      raise Failed, "There is no dump at #{file}." unless File.file?(file) && File.readable?(file)

      if source_checkpoint || stage_receipt
        raise Refused, "Runtime handoff needs a checkpoint, receipt path and --stage-runtime." unless source_checkpoint && stage_receipt && stage_runtime

        handoff = RuntimeHandoff.new(source_checkpoint, target, phase: "fenced")
        handoff.verify_archive!(file)
      end
      if stage_runtime
        raise Refused, "--stage-runtime cannot replace a database." if replace
        if database_exists?(target)
          raise Refused, "The destination database #{target.database} already exists." unless handoff

          handoff.write_receipt!(stage_receipt)
          return target
        end
      else
        changed, kept = recover_interrupted!(target, spawner)
        if holds_events?(target) && !replace
          done = changed.empty? ? "Nothing was changed." : "It was not changed, but first bin/restore #{changed.join('; ')}."
          raise Refused, [ "The database #{target.database} holds events.", done, *kept,
                           "To replace it with the dump, run bin/restore again with --replace." ].join(" ")
        end
        (changed.map { |line| "bin/restore #{line}." } + kept).each { |line| warn line }
      end

      tool!(target, spawner, "pg_restore", "--list", file)
      staging = staging_target(target)
      restore_into(staging, file, workspace_id, spawner, stage_runtime: stage_runtime, watermarks: handoff&.watermarks)
      if stage_runtime
        # Publish only by renaming. A destination created during replay wins
        # the race and the verified staging database remains recoverable.
        handoff&.hold!(staging)
        rename_database(target, from: staging.database, stage_runtime: true)
        handoff&.write_receipt!(stage_receipt)
      else
        replace_with(target, staging, spawner)
      end
      target
    end

    # PostgreSQL truncates identifiers to 63 bytes. A suffixed long name
    # could otherwise expose the destination while it was still being filled.
    def staging_target(target) = beside(target, STAGING)

    # <database><mark><8 hex digits>, or leverage<mark><8 hex digits> when
    # that would pass PostgreSQL's 63 bytes.
    def beside(target, mark)
      raise Refused, "The destination database name exceeds 63 bytes." if target.database.bytesize > 63

      target.with(database: "#{beside_prefix(target, mark)}#{SecureRandom.hex(4)}")
    end

    def beside_prefix(target, mark)
      prefix = "#{target.database}#{mark}"
      prefix.bytesize + 8 <= 63 ? prefix : "leverage#{mark}"
    end

    # What a killed ordinary restore leaves beside the database, cleared up
    # before the next one. Returns what it changed and what it kept, one
    # line each. With no database under the name, the one set-aside copy
    # takes it back; with several it stops, renaming none, for the
    # maintainer to choose. A set-aside copy beside the database is the
    # earlier database of a swap that committed. It is dropped only when it
    # carries CONFIRMED_ASIDE, that is when its restore knew the swap had
    # committed; an unmarked one, whose restore reported an unknown outcome
    # (or came from a build before the mark), is kept and named, as the
    # maintainer may still count on it. This build's staging copies, of a
    # restore that never published, are dropped; a staging copy that
    # refuses connections is a held runtime stage (RuntimeHandoff), and
    # stays. A copy with an earlier build's staging name may be the only one
    # left (that build dropped the database before the rename), so it is
    # dropped only once it is shown to be redundant (earlier_copy_kept_because),
    # within budget seconds of clock. earlier_only stops there, for a start.
    def recover_interrupted!(target, spawner, budget: EARLIER_COPIES_BUDGET, digest_timeout: DIGEST_TIMEOUT,
                             earlier_only: false, clock: method(:monotonic))
      rows = with_pg(target, MAINTENANCE_DATABASE) do |pg|
        pg.exec("SELECT datname, datallowconn, shobj_description(oid, 'pg_database') AS note FROM pg_database").to_a
      end
      left = ->(mark) { rows.select { |row| row["datname"].match?(/\A#{Regexp.escape(beside_prefix(target, mark))}\h{8}\z/) } }
      asides = left.call(SET_ASIDE)
      confirmed = asides.select { |row| row["note"] == CONFIRMED_ASIDE }.map { |row| row["datname"] }
      asides = asides.map { |row| row["datname"] }
      staged = left.call(STAGING).select { |row| row["datallowconn"] == "t" }.map { |row| row["datname"] }
      live = rows.any? { |row| row["datname"] == target.database }
      changed = []
      kept = []
      digests = {}
      deadline = clock.call + budget
      time_left = lambda do
        left_now = deadline - clock.call
        raise OutOfTime unless left_now.positive?

        [ left_now, digest_timeout ].min
      end
      left.call(EARLIER_STAGING).each do |row|
        name = row["datname"]
        reason = begin
          time_left.call
          why = earlier_copy_kept_because(target, row, live: live, digests: digests, time_left: time_left)
          unless why
            drop_database(target.with(database: name), spawner: spawner)
            changed << "dropped #{name}, left by an earlier build: #{target.database} holds every event it holds"
          end
          why
        rescue OutOfTime
          OUT_OF_TIME
        rescue Failed => error
          "it could not be checked or dropped: #{error.message}"
        end
        next unless reason

        kept << "#{name} was left by a restore or upgrade of an earlier build and is kept, as it may be the " \
                "only copy of the database (#{reason}): drop it by hand once it is not needed."
      end
      return [ changed, kept ] if earlier_only

      unless rows.any? { |row| row["datname"] == target.database }
        if asides.size > 1
          raise Failed, "there is no database #{target.database}, and several set-aside copies: #{asides.join(', ')}. " \
                        "None was renamed: rename the one to keep to #{target.database} by hand."
        end
        if asides.one?
          begin
            rename_database(target, from: asides.first)
          rescue Failed => error
            raise Failed, "there is no database #{target.database}, and its set-aside copy #{asides.first} could not " \
                          "take the name back (rename it by hand): #{error.message}"
          end
          changed << "gave #{asides.first}, set aside by an interrupted restore, its name #{target.database} back"
          asides = confirmed = []
        end
      end
      (asides - confirmed).each do |name|
        kept << "#{name} was set aside by a restore whose swap was never confirmed to have committed, and is kept, " \
                "as it may be the earlier database: check which database #{target.database} is, then drop it by hand."
      end
      (confirmed + staged).each do |name|
        drop_database(target.with(database: name), spawner: spawner)
        changed << "dropped #{name}, left by an interrupted restore"
      end
      [ changed, kept ]
    end

    # Why an earlier build's staging copy must be kept, or nil when it is
    # redundant: its name is the database's own, the database under the
    # live name exists, the copy takes connections and has none, holds
    # events, and for each of its workspaces the live database holds the
    # same events up to the copy's last one. Events are never changed or
    # deleted, so a copy the live log has moved past still matches; restore
    # gives events the transaction id 0, so xact_id is left out of the
    # comparison, and so is every table but events: a copy whose other
    # tables alone differ is dropped (ADR 0038). digests caches the live
    # database's answers in one run; time_left gives the seconds a
    # comparison may take, and raises OutOfTime when there are none.
    def earlier_copy_kept_because(target, row, live:, time_left:, digests: {})
      name = row["datname"]
      unless beside_prefix(target, EARLIER_STAGING) == "#{target.database}#{EARLIER_STAGING}"
        return "its name is too long to say which database it was copied from"
      end
      # Earlier builds named the copies of every database longer than 44
      # bytes leverage_restoring_<hex>, the very name a copy of "leverage"
      # takes.
      if target.database == "leverage"
        return "its name is also the one an earlier build gave copies of databases with long names"
      end
      return "there is no database #{target.database}" unless live
      return "it refuses connections" unless row["datallowconn"] == "t"

      in_use = with_pg(target, MAINTENANCE_DATABASE) do |pg|
        pg.exec_params("SELECT count(*) FROM pg_stat_activity WHERE datname = $1", [ name ]).getvalue(0, 0).to_i.positive?
      end
      return "it is in use" if in_use

      copy = event_digests(target, name, timeout: time_left.call)
      return "it holds no events" if copy.empty?

      same = copy.all? do |workspace, (last, count, digest)|
        live_digest = digests[[ workspace, last ]] ||=
          event_digests(target, target.database, workspace: workspace, upto: last,
            timeout: time_left.call)[workspace]
        live_digest == [ last, count, digest ]
      end
      same ? nil : "its events differ from those of #{target.database}"
    end

    # { workspace_id => [ last seq, count, digest ] } of the events in a
    # database, all of them or one workspace's up to a seq. Each row is
    # hashed on its own, so the aggregate stays small for any log, and a
    # statement that runs past timeout seconds fails, so a start is never
    # held up for long: the copy is then kept.
    def event_digests(target, database, timeout:, workspace: nil, upto: nil)
      with_pg(target, database) do |pg|
        pg.exec("SET statement_timeout = #{[ (timeout * 1000).ceil, 1 ].max}")
        next {} if pg.exec("SELECT to_regclass('public.events')").getvalue(0, 0).nil?

        filter = workspace ? "WHERE workspace_id = $1 AND seq <= $2" : ""
        sql = "SELECT workspace_id::text, max(seq)::text, count(*)::text, " \
              "md5(string_agg(md5((to_jsonb(e) - 'xact_id')::text), '' ORDER BY seq)) FROM public.events e " \
              "#{filter} GROUP BY workspace_id"
        result = workspace ? pg.exec_params(sql, [ workspace, upto ]) : pg.exec(sql)
        result.values.to_h { |id, last, count, digest| [ id, [ last, count, digest ] ] }
      end
    end

    # Makes staging from the dump, brings its schema to this version's,
    # gives the roles their rights (after the migrations, so that a table
    # they add has its own) and runs the replay test there. The migrations
    # include the one that rebuilds the steps of promoted Imaginarium ideas
    # (StepRepair); the call below is that repair for a schema that was
    # already current, and does nothing once the migration has run. On any
    # failure or graceful interruption, discard the unfinished copy we
    # created. Leave the destination untouched.
    def restore_into(staging, file, workspace_id, spawner, stage_runtime: false, watermarks: nil)
      tool!(staging, spawner, "createdb", *staging.connection_args, "--maintenance-db=#{MAINTENANCE_DATABASE}",
        staging.database)
      created = true
      pg_restore!(staging, spawner, file, "pre-data", "data")
      forget_transaction_ids(staging)
      pg_restore!(staging, spawner, file, "post-data")
      connected_to(staging) do
        load_tasks
        # The restored copy is compared with the frozen source before any
        # migration changes it.
        if watermarks
          actual = ActiveRecord::Base.lease_connection.select_all(<<~SQL).to_a
            SELECT workspaces.id, count(events.seq) AS count, coalesce(max(events.seq), 0) AS last
            FROM workspaces LEFT JOIN events ON events.workspace_id = workspaces.id
            GROUP BY workspaces.id ORDER BY workspaces.id
          SQL
          raise Refused, "The restored workspace watermarks differ from the frozen source." unless actual == watermarks
        end
        migrate!(earliest_only: stage_runtime)
        end_bearer_tokens!
        BackupRun.delete_all if stage_runtime # The new runtime has its own backup folder.
        DbGrants.apply(ActiveRecord::Base.lease_connection)
        StepRepair.call unless StepRepair.migrated?
        verify!(workspace_id)
      end
      verified = true
    rescue StandardError => error
      raise if error.is_a?(Failed)

      raise Failed, "#{error.class.name}: #{first_line(error.message)}"
    ensure
      drop_quietly(staging, spawner) if created && !verified
    end

    # Ends, in staging, every bearer token the dump holds (question 47). A
    # dump cannot know what was revoked after it was made: an owner who
    # signed out, an agent removed or given a new token, a helper started
    # again. So every owner session is deleted, as sign_out deletes one, and
    # the owner signs in again; every seat's token_hash is cleared, as
    # Remove and a stopped run clear it, so an agent that connects on its
    # own is connected again; no seat is wanted running, so no agent the
    # app runs starts again until the owner's Start, and no seat waits on
    # an automatic restart of the dump (its deadline and request are
    # cleared; the request row and the attempt count stay, for the log),
    # which would otherwise keep SeatRestarts.recovering? true and the
    # owner's Start from being started again after a new helper; and the
    # helper's token_hash becomes the digest of a token nobody holds, until
    # the app issues it a new one at its start. The owner's binding to a hosted
    # account is in users, and stays. None of these columns is rebuilt from
    # the log, and none of their writers writes an event, so the log and the
    # replay test are as they were.
    def end_bearer_tokens!
      Session.delete_all
      Seat.update_all(token_hash: nil, wanted_running: false, run_restart_request_id: nil, run_restart_due_at: nil)
      Helper.find_each { |helper| helper.update_columns(token_hash: Tokens.digest(Tokens.issue(:helper))) }
    end

    # pg_restore of the named sections of the dump into staging. The
    # tables and their rows are pre-data and data; the indexes, the
    # constraints and the triggers are post-data.
    def pg_restore!(staging, spawner, file, *sections)
      tool!(staging, spawner, "pg_restore", *RESTORE_FLAGS, *sections.map { |section| "--section=#{section}" },
        *staging.connection_args, "--dbname", staging.database, file)
    end

    # Gives every restored event the transaction id 0. events.xact_id
    # holds the id of the transaction that wrote the row, and the state
    # trigger lets a task's state change only when an event of the task
    # carries the current transaction's id (DB-6). An id means something
    # only in the cluster that issued it: a new cluster, as after a lost
    # volume, issues the same numbers again, and a restored row would then
    # stand in for an event that a later transaction never wrote. No
    # transaction has the id 0. Done between the data and the triggers,
    # so the append-only trigger is not there yet and is never switched
    # off.
    def forget_transaction_ids(staging)
      with_pg(staging, staging.database) do |pg|
        next if pg.exec("SELECT to_regclass('public.events')").getvalue(0, 0).nil?

        pg.exec("UPDATE public.events SET xact_id = '0'")
      end
    end

    # Gives staging the target's name, in one transaction that first
    # renames the target (when there is one) to a set-aside name, so the
    # name always belongs to one of the two. A swap that fails rolls back:
    # the target is kept as it was and staging is dropped. A swap whose
    # connection fails may have committed all the same, as when the reply
    # to its COMMIT is lost, so before it says anything the restore waits
    # for the swap's server session to end and looks (swap_committed?);
    # when the server cannot be reached to look, the outcome is unknown and
    # is reported so, never as kept. The transaction clears any comment on
    # the target, so a set-aside copy carries CONFIRMED_ASIDE only once
    # the commit is confirmed and the mark is written; then it is dropped.
    # If the drop fails the restore has still happened, so the copy is
    # named and the next run drops it. The next run keeps an unmarked copy,
    # which may be the earlier database.
    def replace_with(target, staging, spawner, settle: SWAP_SETTLE)
      aside = beside(target, SET_ASIDE)
      live = nil
      backend = nil
      begin
        with_pg(target, MAINTENANCE_DATABASE) do |pg|
          backend = pg.backend_pid
          pg.transaction do
            live = pg.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [ target.database ]).ntuples == 1
            if live
              pg.exec("COMMENT ON DATABASE #{pg.quote_ident(target.database)} IS NULL")
              rename_in(pg, target.database, aside.database)
            end
            rename_in(pg, staging.database, target.database)
          end
        rescue PG::ObjectInUse => error
          raise InUse, first_line(error.message)
        end
      rescue InUse => error
        raise_kept(target, staging, spawner, error)
      rescue Failed => error
        committed = begin
          swap_committed?(target, aside, staging, live: live, backend: backend, settle: settle)
        rescue Failed => check
          raise Failed, unknown_outcome(target, aside, staging, live, error, check)
        end
        raise_kept(target, staging, spawner, error) unless committed

        warn "The swap's connection failed (#{error.message}), but the swap had committed: " \
             "#{target.database} is the restored database."
      end
      return unless live

      confirmed = begin
        with_pg(target, MAINTENANCE_DATABASE) do |pg|
          pg.exec("COMMENT ON DATABASE #{pg.quote_ident(aside.database)} IS #{pg.escape_literal(CONFIRMED_ASIDE)}")
        end
        true
      rescue Failed
        false
      end
      begin
        drop_database(aside, spawner: spawner)
      rescue Failed => error
        later = confirmed ? "the next bin/restore drops it, or drop it by hand" : "drop it by hand"
        warn "The restore finished, but the earlier database, set aside as #{aside.database}, could not be dropped " \
             "(#{later}): #{error.message}"
      end
    end

    # Whether a swap whose connection failed committed. Waits up to settle
    # seconds for its server session (backend) to end, so the look never
    # reads the catalog from before a commit still under way. Only the
    # commit makes the set-aside name; with no database under the name
    # before the swap (live false), only the commit takes the staging name
    # away and gives it to the target. Raises Failed when it cannot tell.
    def swap_committed?(target, aside, staging, live:, backend:, settle:, clock: method(:monotonic))
      with_pg(target, MAINTENANCE_DATABASE) do |pg|
        deadline = clock.call + settle
        while backend && pg.exec_params("SELECT 1 FROM pg_stat_activity WHERE pid = $1", [ backend ]).ntuples == 1
          raise Failed, "the swap's server session #{backend} was still running after #{settle} s" if clock.call > deadline

          sleep 0.1
        end
        names = pg.exec_params("SELECT datname FROM pg_database WHERE datname = ANY($1::text[])",
          [ PG::TextEncoder::Array.new.encode([ aside, staging, target ].map(&:database)) ]).column_values(0)
        next true if names.include?(aside.database)

        live == false && names.include?(target.database) && !names.include?(staging.database)
      end
    end

    def unknown_outcome(target, aside, staging, live, error, check)
      either = if live == false
        "The database #{target.database} may be the restored one, or there may be none, with the restored copy " \
          "still named #{staging.database}."
      else
        "The database #{target.database} may be the restored one, with the earlier one set aside as " \
          "#{aside.database}, or the earlier one, with the restored copy still named #{staging.database}. " \
          "No bin/restore drops #{aside.database}."
      end
      "the outcome of the swap is unknown: its connection failed, possibly after its COMMIT (#{error.message}), " \
        "and the server could not be reached to see whether it committed (#{check.message}). #{either} " \
        "The next bin/restore drops #{staging.database} if it is still there. Once the server answers, check " \
        "which database #{target.database} is before you drop any copy by hand or run bin/restore again."
    end

    # A swap that did not commit: the target is as it was. Drops staging and
    # raises the Failed that says so.
    def raise_kept(target, staging, spawner, error)
      copy = if drop_quietly(staging, spawner)
        "the restored copy #{staging.database} was removed"
      else
        "the restored copy #{staging.database} could not be removed (the next bin/restore drops it)"
      end
      if error.is_a?(InUse)
        raise Failed, "the database #{target.database} is in use, so it was kept as it was and #{copy}. " \
                      "Stop the API, the sweep and the backup, then run bin/restore again (#{error.message})."
      end
      raise Failed, "the restored copy could not take the name #{target.database}, so the database was kept " \
                    "as it was and #{copy}: #{error.message}"
    end

    def rename_in(pg, from, to)
      pg.exec("ALTER DATABASE #{pg.quote_ident(from)} RENAME TO #{pg.quote_ident(to)}")
    end

    # Whether the database was dropped.
    def drop_quietly(target, spawner)
      drop_database(target, spawner: spawner)
      true
    rescue Failed
      false
    end

    # Gives the database from its name the target's, over the maintenance
    # database.
    def rename_database(target, from:, stage_runtime: false)
      with_pg(target, MAINTENANCE_DATABASE) do |pg|
        pg.exec("ALTER DATABASE #{pg.quote_ident(from)} RENAME TO #{pg.quote_ident(target.database)}")
      rescue PG::DuplicateDatabase, PG::UniqueViolation
        raise unless stage_runtime && database_exists?(target)

        raise Refused, "The destination #{target.database} appeared during staging. " \
                       "Both databases were kept. Inspect #{from} and #{target.database} before starting the runtime."
      end
    rescue Refused
      raise
    rescue Failed => error
      raise Failed, "the restored database #{from} could not take the name #{target.database} " \
                    "(rename it by hand): #{error.message}"
    end

    # Through psql, which the native workspace's PostgreSQL ships (it has
    # no dropdb). Like dropdb without --force, it refuses a database
    # another session is connected to.
    def drop_database(target, spawner: SPAWN)
      tool!(target, spawner, "psql", "--no-psqlrc", "--quiet", "--set", "ON_ERROR_STOP=1", *target.connection_args,
        "--dbname", MAINTENANCE_DATABASE, "--command", "DROP DATABASE IF EXISTS #{PG::Connection.quote_ident(target.database)}")
    end

    def database_exists?(target)
      with_pg(target, MAINTENANCE_DATABASE) do |pg|
        pg.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [ target.database ]).ntuples == 1
      end
    end

    # Whether the database exists and its events table holds a row.
    def holds_events?(target)
      return false unless database_exists?(target)

      with_pg(target, target.database) do |pg|
        next false if pg.exec("SELECT to_regclass('public.events')").getvalue(0, 0).nil?

        pg.exec("SELECT EXISTS (SELECT 1 FROM public.events)").getvalue(0, 0) == "t"
      end
    end

    # --- private -------------------------------------------------------------

    def dump(target, partial, spawner)
      reader, writer = IO.pipe
      argv = [ "pg_dump", *DUMP_FLAGS, *target.connection_args, "--dbname", target.database ]
      pid = spawner.call(target.env, argv, in: File::NULL,
        out: [ partial, File::WRONLY | File::CREAT | File::EXCL, 0o600 ], err: writer)
      writer.close
      message = reader.read
      _pid, status = Process.wait2(pid)
      raise Failed, "pg_dump exited #{status.exitstatus}: #{first_line(message)}" unless status.success?
    ensure
      writer&.close unless writer&.closed?
      reader&.close
    end

    # The row for a finished dump. A row that cannot be written takes its
    # file with it, so no dump is left that pruning would never remove.
    def record(path, name, at)
      BackupRun.create!(ran_at: at, file_name: name, bytes: File.size(path))
    rescue ActiveRecord::ActiveRecordError => error
      remove_quietly(path)
      raise Failed, "the backup_runs row was not written: #{error.class.name.demodulize}"
    end

    # Runs a PostgreSQL tool and raises Failed with its own message when it
    # fails.
    def tool!(target, spawner, *argv)
      reader, writer = IO.pipe
      pid = spawner.call(target.env, argv, in: File::NULL, out: writer, err: writer)
      writer.close
      message = reader.read
      _pid, status = Process.wait2(pid)
      raise Failed, "#{argv.first} failed: #{message.strip}" unless status.success?
    rescue SystemCallError => error
      raise Failed, "#{argv.first} could not run: #{error.message}"
    ensure
      writer&.close unless writer&.closed?
      reader&.close
    end

    def with_pg(target, database)
      pg = PG.connect(host: target.host, port: target.port, user: target.username, password: target.password,
        dbname: database)
      yield pg
    rescue PG::Error => error
      raise Failed, "could not reach #{database}: #{first_line(error.message)}"
    ensure
      pg&.close
    end

    # Runs the block connected to the target's database, and gives the
    # connection back after.
    def connected_to(target)
      original = ActiveRecord::Base.connection_db_config
      return yield if original.database == target.database

      begin
        ActiveRecord::Base.establish_connection(original.configuration_hash.merge(database: target.database))
        yield
      ensure
        ActiveRecord::Base.establish_connection(original)
      end
    end

    # Runs, on the database now connected, every migration its
    # schema_migrations does not name, as the owner role: what the server's
    # db:prepare would do at its next start, done here so that the replay
    # test reads the columns it expects. Nothing to run when the dump is of
    # this version. A dump that names a migration this version does not
    # have was made by a later one, whose log this code cannot vouch for
    # and whose schema no migration here takes back: it is refused. A
    # runtime stage (earliest_only) also refuses a dump that lacks one of
    # this version's migrations older than its own newest: it runs only the
    # migrations that follow all of the dump's, as an upgrade does. No
    # schema file is written.
    def migrate!(earliest_only: false)
      pool = ActiveRecord::Base.connection_pool
      context = ActiveRecord::MigrationContext.new(Rails.application.paths["db/migrate"].existent,
        pool.schema_migration, pool.internal_metadata)
      applied = context.get_all_versions
      known = context.migrations.map(&:version)
      unknown = applied - known
      unless unknown.empty?
        raise Failed, "the dump was made by a later version of Leverage than this one (it names the " \
                      "migration #{unknown.max}, which this version does not have). Restore it with that version."
      end
      missing = known.sort.first(applied.size) - applied
      if earliest_only && missing.any?
        raise Refused, "A runtime stage runs only the migrations that follow all of the dump's, " \
                       "and the dump lacks the migration #{missing.min}."
      end

      context.migrate
      ActiveRecord::Base.descendants.each(&:reset_column_information)
    end

    def verify!(workspace_id)
      task = Rake::Task["leverage:verify_log"]
      task.reenable
      saved = ENV.fetch("WORKSPACE_ID", nil)
      ENV["WORKSPACE_ID"] = workspace_id
      task.invoke
    rescue SystemExit => error
      raise Failed, "the restored log does not pass the replay test (leverage:verify_log)" unless error.success?
    ensure
      ENV["WORKSPACE_ID"] = saved
    end

    # db:grants and leverage:verify_log live in lib/tasks.
    def load_tasks
      require "rake"
      return if Rake::Task.task_defined?("db:grants") && Rake::Task.task_defined?("leverage:verify_log")

      Rails.application.load_tasks
    end

    def database_now
      ActiveRecord::Base.uncached { ActiveRecord::Base.lease_connection.select_value("SELECT clock_timestamp()") }
    end

    def remove_quietly(path)
      File.delete(path) if File.exist?(path)
    rescue SystemCallError
      nil
    end

    def first_line(text) = text.to_s.strip.lines.first.to_s.strip

    def log_error(line)
      Rails.logger.error(line)
    end

    def pause(seconds, stop)
      deadline = monotonic + seconds
      sleep([ 1, deadline - monotonic ].min) while !stop.call && monotonic < deadline
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
