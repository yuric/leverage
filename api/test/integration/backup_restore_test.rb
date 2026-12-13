require "test_helper"
require "open3"
require "tmpdir"
require_relative "../support/trace_runner"
require_relative "../support/walk"
require_relative "../support/old_step_tracker"
require_relative "../support/hosted_grant_stub"

# The restore (milestone 3 plan §2.5, HB-5, HB-6; PRD L921 "a restore
# passes the replay test"). Trace 09's log (milestone 2's commands) is
# committed into the parallel worker's own database, which is dumped by
# the name connection_db_config gives and restored into a scratch database
# named after it that does not exist beforehand: there the replay and the
# audit pass, the events are the same rows, and the application's role has
# its rights again. The dump carries no grant and no owner. A restore over
# a database that holds a log changes nothing without --replace.
#
# The restore's own check is leverage:verify_log, whose audit finds every
# event no command wrote: a trace's setup events are such events (the
# golden test audits a trace after its setup, after_seq). So the restore
# here checks a walk's workspace, whose whole log the engine wrote, and
# the test checks trace 09's after its setup itself.
class BackupRestoreTest < CommittingTestCase
  include OldStepTracker
  include HostedGrantStub

  B = Leverage::Backup
  T = Leverage::Transitions

  setup do
    BackupRun.delete_all
    @started = ActiveRecord::Base.lease_connection.select_value("SELECT clock_timestamp()")
    @folder = Dir.mktmpdir("backup-restore-test")
    @original = ActiveRecord::Base.connection_db_config
    @scratch = "#{@original.database}_restored_#{SecureRandom.hex(3)}"
  end

  teardown do
    ActiveRecord::Base.establish_connection(@original)
    [ @scratch, *restoring_databases ].uniq.each do |name|
      Open3.capture2e(tool_env, "dropdb", *tool_args, "--maintenance-db=postgres", "--if-exists", "--force", name)
    end
    BackupRun.delete_all
    # A walk's owner lets checks through once (milestone 4 plan RT-3), and
    # rule_checks.overridden_by_user_id references users, which the owner
    # tests of this worker delete (WP11's request 5): this test's commits
    # leave no override behind.
    RuleCheck.where.not(overridden_by_user_id: nil).where(created_at: @started..).update_all(overridden_by_user_id: nil)
    FileUtils.rm_rf(@folder)
  end

  def config = @original.configuration_hash
  def tool_env = { "PGPASSWORD" => config[:password].to_s }
  def tool_args = [ "--host", config[:host].to_s, "--port", config[:port].to_s, "--username", config[:username].to_s ]

  def database_exists?(name)
    ActiveRecord::Base.lease_connection.select_value(
      ActiveRecord::Base.sanitize_sql([ "SELECT count(*) FROM pg_database WHERE datname = ?", name ])
    ).to_i == 1
  end

  def on_database(name)
    ActiveRecord::Base.establish_connection(config.merge(database: name))
    yield
  ensure
    ActiveRecord::Base.establish_connection(@original)
  end

  def events_of(workspace_id)
    ActiveRecord::Base.lease_connection.select_all(
      ActiveRecord::Base.sanitize_sql([ "SELECT * FROM events WHERE workspace_id = ? ORDER BY seq", workspace_id ])
    ).to_a
  end

  # A row as the restore must keep it: every column but xact_id, which
  # names a transaction of the cluster the dump was made in.
  def without_xact_id(rows) = rows.map { |row| row.except("xact_id") }

  def triggers_on(table)
    ActiveRecord::Base.lease_connection.select_values(ActiveRecord::Base.sanitize_sql([ <<~SQL, "public.#{table}" ])).sort
      SELECT tgname FROM pg_trigger WHERE tgrelid = ?::regclass AND NOT tgisinternal AND tgenabled = 'O'
    SQL
  end

  def log_figures
    ActiveRecord::Base.lease_connection.select_rows("SELECT count(*), max(seq), max(created_at) FROM events").first
  end

  def privilege?(table, right)
    ActiveRecord::Base.lease_connection.select_value("SELECT has_table_privilege('leverage_app', 'public.#{table}', '#{right}')")
  end

  # bin/restore as the maintainer runs it, pointed at one database: the
  # URL's database wins over config/database.yml's name.
  def bin_restore(database, *args)
    url = "postgres://#{config[:username]}:#{config[:password]}@#{config[:host]}:#{config[:port]}/#{database}"
    Open3.capture3({ "DATABASE_URL" => url, "RAILS_ENV" => "test" }, "bin/restore", *args, chdir: Rails.root.to_s)
  end

  def target(name) = B::Target.current.with(database: name)

  # The programs the signed PostgreSQL of the native Mac workspace ships
  # (scripts/runtime-prototype/native/postgres-tools.json). A spawner that
  # refuses every other one runs a step as that bundle would.
  BUNDLED_TOOLS = %w[createdb initdb pg_ctl pg_dump pg_isready pg_restore postgres psql].freeze
  BUNDLED_ONLY = lambda do |env, argv, **redirects|
    raise Errno::ENOENT, argv.first unless BUNDLED_TOOLS.include?(argv.first)

    B::SPAWN.call(env, argv, **redirects)
  end

  # The database a tool invocation drops, or nil.
  def dropped_by(argv) = argv.first == "psql" ? argv.last[/\ADROP DATABASE IF EXISTS "(.+)"\z/, 1] : nil

  # Trace 09 committed into the worker's database: its rows stay (events
  # cannot be deleted), so they take ids of their own and never meet the
  # ids a later trace run in this database binds.
  def committed_trace = TraceRunner.new("09-core-loop-no-rules", namespace: SecureRandom.uuid).run

  test "a dump of trace 09's log restores into a new database where the replay and the audit pass and the rows are the same" do
    # A hosted workspace keeps its owner across a restore, but a stolen
    # dump must not revive a local bearer signed out after the backup.
    bound_owner = scenario.owner
    bound_owner.update!(hosted_account_id: SecureRandom.uuid)
    previous = scenario.owner_session(bound_owner)
    previous.update!(expires_at: 7.days.from_now)
    runner = committed_trace
    assert_empty runner.failures, runner.failures.join("\n")
    workspace_id = runner.workspace_id
    before = events_of(workspace_id)
    assert_operator before.size, :>, runner.setup_seq
    walk = Walk.new(seed: 909).run
    walked = events_of(walk.workspace_id)

    run = B.run!(folder: @folder, keep: 14)
    path = File.join(@folder, run.file_name)
    refute database_exists?(@scratch), "the scratch database does not exist beforehand"

    out, = capture_io { B.restore(path, target: target(@scratch), workspace_id: walk.workspace_id) }

    assert_match(/workspace #{walk.workspace_id}: #{walked.size} events, replay ok, audit ok/, out)
    assert database_exists?(@scratch)
    assert_equal @original, ActiveRecord::Base.connection_db_config, "the restore gives the connection back"
    live_triggers = { "events" => triggers_on("events"), "tasks" => triggers_on("tasks") }
    refute_empty live_triggers["events"]
    refute_empty live_triggers["tasks"]
    assert(before.none? { |row| row["xact_id"] == "0" }, "the log's own rows name the transactions that wrote them")
    on_database(@scratch) do
      assert_equal bound_owner.hosted_account_id, User.find(bound_owner.id).hosted_account_id
      refute Session.exists?(previous.id), "hosted access requires fresh sign-in after restore"
      assert_equal without_xact_id(before), without_xact_id(events_of(workspace_id))
      assert_equal without_xact_id(walked), without_xact_id(events_of(walk.workspace_id))
      # A transaction id means nothing outside the cluster that issued it,
      # and a new cluster issues the same numbers again: a restored event
      # must never look like one a later transaction wrote (the state
      # trigger, DB-6). No transaction has the id 0.
      assert_equal 0, ActiveRecord::Base.lease_connection.select_value("SELECT count(*) FROM events WHERE xact_id <> '0'")
      assert_equal live_triggers["events"], triggers_on("events"), "the append-only triggers are there, and on"
      assert_equal live_triggers["tasks"], triggers_on("tasks")
      assert_empty Leverage::Replay.diff(workspace_id)
      assert_empty Leverage::LogAudit.call(workspace_id, after_seq: runner.setup_seq)
      assert privilege?("events", "SELECT")
      assert privilege?("events", "INSERT")
      refute privilege?("events", "UPDATE")
      assert privilege?("tasks", "UPDATE")
      assert privilege?("backup_runs", "SELECT")
      refute privilege?("backup_runs", "INSERT")
    end

    # The archive holds no grant at all. It does keep each object's owner
    # (pg_dump ignores --no-owner for an archive format), so the restore
    # drops it: what the restore's own flags write has no OWNER TO either.
    sql, status = Open3.capture2e(tool_env, "pg_restore", "--file=-", path)
    assert status.success?, sql
    assert_includes sql, "CREATE TABLE public.events"
    refute_match(/\bGRANT\b/, sql)
    refute_match(/\bREVOKE\b/, sql)
    restored, status = Open3.capture2e(tool_env, "pg_restore", *B::RESTORE_FLAGS, "--file=-", path)
    assert status.success?, restored
    assert_includes restored, "CREATE TABLE public.events"
    refute_match(/OWNER TO/, restored)
    refute_match(/\bGRANT\b/, restored)
  end

  test "a one-off dump (-once) restores, as bin/restore does, and passes the replay test" do
    walk = Walk.new(seed: 909).run
    walked = events_of(walk.workspace_id)

    run = B.run!(folder: @folder, keep: 14, once: true)
    path = File.join(@folder, run.file_name)

    assert_match(/-once\.dump\z/, run.file_name)
    assert BackupRun.exists?(file_name: run.file_name), "a one-off dump has its row, like any dump"
    out, = capture_io { B.restore(path, target: target(@scratch), workspace_id: walk.workspace_id) }
    assert_match(/workspace #{walk.workspace_id}: #{walked.size} events, replay ok, audit ok/, out)
    on_database(@scratch) do
      assert_equal without_xact_id(walked), without_xact_id(events_of(walk.workspace_id))
      assert_empty Leverage::Replay.diff(walk.workspace_id)
    end
  end

  def psql!(database, statement)
    out, status = Open3.capture2e(tool_env, "psql", *tool_args, "--dbname", database, "--quiet", "--set",
      "ON_ERROR_STOP=1", "--command", statement)
    assert status.success?, out
    out
  end

  # A dump of the worker's database as an earlier version of Leverage
  # would have made it: restored beside it, changed there by the
  # statement, and dumped again with the backup's own flags.
  def dump_changed_by(path, statement, name: "earlier")
    earlier = "#{@scratch}_#{name}"
    out, status = Open3.capture2e(tool_env, "createdb", *tool_args, "--maintenance-db=postgres", earlier)
    assert status.success?, out
    out, status = Open3.capture2e(tool_env, "pg_restore", *B::RESTORE_FLAGS, *tool_args, "--dbname", earlier, path)
    assert status.success?, out
    psql!(earlier, statement)
    changed = File.join(@folder, "leverage-#{name}.dump")
    out, status = Open3.capture2e(tool_env, "pg_dump", *B::DUMP_FLAGS, *tool_args, "--dbname", earlier, "--file", changed)
    assert status.success?, out
    changed
  end

  # Restoring a pre-Imaginarium dump exercises each subsequent schema upgrade.
  NEWEST_MIGRATION = "20261213120000".freeze # AddProjectBuildCommands
  SYNC_SINGLE_LOGIN_MIGRATION = "20261210160000".freeze # SyncSingleLoginFromProviderDescriptors
  AGENT_MANAGEMENT_MIGRATION = "20261207150000".freeze # AddAgentManagement
  AGENT_ACTIONS_MIGRATION = "20261207140000".freeze # AddAgentOutwardActions
  WAIT_TAGS_MIGRATION = "20261207130000".freeze # AllowWaitTaskTags
  BOARD_READ_MIGRATION = "20261207120000".freeze # AddBoardReadToSeats
  TASK_RUNS_MIGRATION = "20261204120000".freeze # CreateTaskRuns
  FAILED_MENTION_ENDING_MIGRATION = "20261203120000".freeze # AllowFailedMentionAttemptEnding
  IMAGE_TOOL_MIGRATION = "20261203010000".freeze
  MENTION_RUN_CEILING_MIGRATION = "20261202013800".freeze
  MENTION_CREDENTIAL_MIGRATION = "20261202013700".freeze
  ANALYTICS_INDEX_MIGRATION = "20261202013647".freeze
  HOSTED_APPS_MIGRATION = "20261202010000".freeze
  FLOOR_INDEX_MIGRATION = "20261201030400".freeze # IndexAgentFloorReads
  DIRECTING_VIEWS_MIGRATION = "20261201030300".freeze
  DIRECTING_CHAT_MIGRATION = "20261201030200".freeze
  DIRECTING_SOLUTIONS_MIGRATION = "20261201030100".freeze
  DIRECTING_TASK_MIGRATION = "20261201030000".freeze
  RUN_SPEND_CEILING_MIGRATION = "20261201020000".freeze
  SINGLE_LOGIN_MIGRATION = "20261201010000".freeze
  IMAGINARIUM_CATALOG_MIGRATION = "20261130000400".freeze
  ADOPTION_LIMIT_MIGRATION = "20261130000300".freeze
  LEASE_BUDGET_MIGRATION = "20261130000200".freeze
  ADOPTION_ATTEMPTS_MIGRATION = "20261130000100".freeze
  HOSTED_LEASE_MIGRATION = "20261130000000".freeze
  HOSTED_BINDING_MIGRATION = "20261129210000".freeze
  AGENT_RESTART_MIGRATION = "20261129000100".freeze
  COMMENTS_MIGRATION = "20261129000000".freeze
  STEP_REPAIR_MIGRATION = "20261125190000".freeze
  IMAGINARIUM_SOURCE_MIGRATION = "20261125000100".freeze
  BEFORE_NEWEST_MIGRATION = <<~SQL.freeze
    ALTER TABLE projects DROP COLUMN build_commands;
    ALTER TABLE workspaces DROP CONSTRAINT workspaces_plan_agents_count,
      DROP COLUMN plan_agents_count, DROP COLUMN plan_agents_count_sent_at;
    ALTER TABLE seats DROP COLUMN manage_agents, DROP COLUMN added_by_seat_id;
    ALTER TABLE actions DROP CONSTRAINT actions_condition_length, DROP CONSTRAINT actions_deploy_is_the_owners,
      DROP COLUMN added_by_seat_id, DROP COLUMN condition, DROP COLUMN start_evidence;
    ALTER TABLE seats DROP COLUMN may_add_actions;
    ALTER TABLE tasks DROP COLUMN added_from_task_id;
    ALTER TABLE task_tags DROP CONSTRAINT task_tags_wait_names_a_task, DROP CONSTRAINT task_tags_kind,
      ADD CONSTRAINT task_tags_kind CHECK (kind IN ('blocked', 'warning'));
    DROP TABLE board_read_counts;
    ALTER TABLE seats DROP COLUMN may_read_board, DROP COLUMN board_project_ids;
    DROP TABLE task_run_entries, task_runs;
    DROP INDEX index_events_on_workspace_id_and_type_and_effective_at, index_task_steps_on_workspace_id_and_opened_at,
      index_task_steps_on_workspace_id_and_closed_at, index_inbox_items_on_workspace_id_and_opened_at;
    DROP INDEX index_holds_one_open_hosted_reason_per_task;
    ALTER TABLE actions DROP CONSTRAINT actions_hosted_fields_only_on_a_deploy,
      DROP CONSTRAINT actions_app_address_is_https, DROP CONSTRAINT actions_image_digest_is_sha256,
      DROP COLUMN image_digest, DROP COLUMN grant_id, DROP COLUMN app_address;
    ALTER TABLE reviews DROP CONSTRAINT reviews_snapshot_hash_with_path, DROP CONSTRAINT reviews_snapshot_hash_is_sha256,
      DROP COLUMN snapshot_hash, DROP COLUMN snapshot_path;
    DROP INDEX index_tasks_ready_in_claim_order, index_events_on_workspace_id_and_type_and_subject_id;
    DROP TABLE task_labels, labels, views;
    ALTER TABLE workspaces DROP COLUMN default_views_seeded_at;
    DROP TABLE mention_attempts, mentions, chat_messages, seat_capabilities;
    DROP TABLE access_responses, access_requests, inbox_notes;
    DROP INDEX index_inbox_items_open_by_subject;
    ALTER TABLE inbox_items DROP COLUMN revision, DROP COLUMN recommended_choice,
      DROP COLUMN recommendation_reason, DROP COLUMN suggested_value, DROP COLUMN content_deleted_at;
    ALTER TABLE questions DROP COLUMN solutions;
    ALTER TABLE jobs DROP COLUMN item_revision;
    DROP TABLE tag_release_exclusions, task_tags;
    DROP TRIGGER tasks_date_state_change ON tasks;
    DROP FUNCTION leverage_date_task_state_change();
    ALTER TABLE tasks DROP COLUMN delegate_seat_id, DROP COLUMN state_changed_at;
    ALTER TABLE credentials DROP CONSTRAINT credentials_run_spend_ceiling_is_a_tokens, DROP COLUMN run_spend_ceiling;
    DROP INDEX index_credentials_one_single_login_per_workspace;
    ALTER TABLE credentials DROP COLUMN single_login;
    CREATE UNIQUE INDEX index_credentials_one_gemini_login_per_workspace ON credentials (workspace_id)
      WHERE provider = 'gemini' AND kind = 'login';
    DROP TABLE imaginarium_catalogs;
    DROP TABLE hosted_adoption_attempts;
    ALTER TABLE sessions DROP COLUMN lease_boot_id, DROP COLUMN lease_remaining_us,
      DROP COLUMN lease_wall_at, DROP COLUMN lease_elapsed_us, DROP COLUMN lease_expired_at;
    ALTER TABLE sessions DROP COLUMN expires_at;
    ALTER TABLE users DROP COLUMN hosted_account_id;
    DROP INDEX one_open_agent_restart_item;
    ALTER TABLE seats DROP COLUMN run_restart_attempts, DROP COLUMN run_restart_due_at,
      DROP COLUMN run_restart_request_id, DROP COLUMN run_started_at;
    DROP TABLE comments;
    ALTER TABLE tasks DROP CONSTRAINT tasks_imaginarium_source,
      DROP COLUMN imaginarium_entry_id, DROP COLUMN imaginarium_catalog_version;
    DELETE FROM schema_migrations WHERE version IN
      ('#{NEWEST_MIGRATION}', '#{SYNC_SINGLE_LOGIN_MIGRATION}', '#{AGENT_MANAGEMENT_MIGRATION}', '#{AGENT_ACTIONS_MIGRATION}', '#{WAIT_TAGS_MIGRATION}', '#{BOARD_READ_MIGRATION}', '#{TASK_RUNS_MIGRATION}', '#{FAILED_MENTION_ENDING_MIGRATION}', '#{IMAGE_TOOL_MIGRATION}', '#{MENTION_RUN_CEILING_MIGRATION}', '#{MENTION_CREDENTIAL_MIGRATION}', '#{ANALYTICS_INDEX_MIGRATION}', '#{HOSTED_APPS_MIGRATION}', '#{FLOOR_INDEX_MIGRATION}', '#{DIRECTING_VIEWS_MIGRATION}', '#{DIRECTING_CHAT_MIGRATION}', '#{DIRECTING_SOLUTIONS_MIGRATION}', '#{DIRECTING_TASK_MIGRATION}',
       '#{RUN_SPEND_CEILING_MIGRATION}', '#{SINGLE_LOGIN_MIGRATION}', '#{IMAGINARIUM_CATALOG_MIGRATION}', '#{ADOPTION_LIMIT_MIGRATION}',
       '#{LEASE_BUDGET_MIGRATION}', '#{ADOPTION_ATTEMPTS_MIGRATION}', '#{HOSTED_LEASE_MIGRATION}',
       '#{HOSTED_BINDING_MIGRATION}', '#{AGENT_RESTART_MIGRATION}', '#{COMMENTS_MIGRATION}',
       '#{STEP_REPAIR_MIGRATION}', '#{IMAGINARIUM_SOURCE_MIGRATION}');
  SQL

  test "a packaged upgrade proves its private backup restores before migration and refuses a newer workspace" do
    out, status = Open3.capture2e(tool_env, "createdb", *tool_args, "--maintenance-db=postgres", @scratch)
    assert status.success?, out
    out, status = Open3.capture2e(tool_env, "psql", *tool_args, "--dbname", @scratch, "--quiet",
      "--set", "ON_ERROR_STOP=1", "--file", Rails.root.join("db/structure.sql").to_s)
    assert status.success?, out
    id = on_database(@scratch) { Walk.new(seed: 606).run.workspace_id }
    psql!(@scratch, BEFORE_NEWEST_MIGRATION)
    on_database(@scratch) { assert_raises(B::Refused) { B.require_public_schema! } }
    capture_io { B.prepare_public_upgrade!(folder: @folder, target: target(@scratch), spawner: BUNDLED_ONLY) }
    assert_equal [ @scratch ], restoring_databases, "the verified staging copy is dropped with the bundled programs"
    dump = Dir[File.join(@folder, "before-upgrade-*.dump")].sole
    assert_equal 0o600, File.stat(dump).mode & 0o777
    on_database(@scratch) do
      assert_includes migration_versions, NEWEST_MIGRATION
      assert_includes migration_versions, SYNC_SINGLE_LOGIN_MIGRATION
      assert_includes migration_versions, FLOOR_INDEX_MIGRATION
      B.require_public_schema!
      assert_empty Leverage::Replay.diff(id)
    end
    psql!(@scratch, "INSERT INTO schema_migrations(version) VALUES ('29991231000000')")
    assert_raises(B::Refused) { B.prepare_public_upgrade!(folder: @folder, target: target(@scratch)) }
    on_database(@scratch) do
      assert_includes migration_versions, "29991231000000"
      assert_empty Leverage::Replay.diff(id)
    end
    assert_equal [ dump ], Dir[File.join(@folder, "before-upgrade-*.dump")]
    assert File.exist?(File.join(@folder, ".incompatible-#{Leverage::ReleasePermit::BUILD}"))
    recovery = "#{@scratch}_recovered"
    capture_io { B.restore(dump, target: target(recovery)) }
    on_database(recovery) do
      assert_empty Leverage::Replay.diff(id)
      assert_includes migration_versions, LEASE_BUDGET_MIGRATION
      refute_includes migration_versions, "29991231000000"
    end
  ensure
    Open3.capture2e(tool_env, "dropdb", *tool_args, "--if-exists", recovery) if recovery
  end

  def migration_versions
    ActiveRecord::Base.lease_connection.select_values("SELECT version FROM schema_migrations")
  end

  def assert_directing_schema_restored
    db = ActiveRecord::Base.lease_connection
    [ DIRECTING_TASK_MIGRATION, DIRECTING_SOLUTIONS_MIGRATION, DIRECTING_CHAT_MIGRATION, DIRECTING_VIEWS_MIGRATION, FLOOR_INDEX_MIGRATION, MENTION_CREDENTIAL_MIGRATION, MENTION_RUN_CEILING_MIGRATION, IMAGE_TOOL_MIGRATION, FAILED_MENTION_ENDING_MIGRATION, TASK_RUNS_MIGRATION, BOARD_READ_MIGRATION, WAIT_TAGS_MIGRATION, AGENT_ACTIONS_MIGRATION, AGENT_MANAGEMENT_MIGRATION, SYNC_SINGLE_LOGIN_MIGRATION, NEWEST_MIGRATION ].each do |version|
      assert_includes migration_versions, version
    end
    tables = %w[task_tags tag_release_exclusions access_requests access_responses inbox_notes
                chat_messages mentions mention_attempts seat_capabilities labels task_labels views task_runs task_run_entries
                board_read_counts]
    tables.each { |table| assert db.table_exists?(table), "#{table} is missing from the restore" }
    { tasks: %w[delegate_seat_id state_changed_at added_from_task_id], questions: %w[solutions],
      projects: %w[build_commands], actions: %w[added_by_seat_id condition start_evidence],
      comments: %w[content_deleted_at], jobs: %w[item_revision], mentions: %w[rearm_required],
      mention_attempts: %w[credential_id run_ceiling_reached], task_tags: %w[content_deleted_at],
      inbox_items: %w[revision recommended_choice recommendation_reason suggested_value content_deleted_at],
      workspaces: %w[default_views_seeded_at plan_agents_count plan_agents_count_sent_at],
      seats: %w[may_add_actions may_read_board board_project_ids manage_agents added_by_seat_id] }.each do |table, columns|
      columns.each { |column| assert db.column_exists?(table, column), "#{table}.#{column} is missing from the restore" }
    end
    assert db.index_exists?(:events, %i[workspace_id type subject_id])
    assert db.index_name_exists?(:tasks, "index_tasks_ready_in_claim_order")
    assert_includes triggers_on("tasks"), "tasks_date_state_change"
    assert db.index_name_exists?(:inbox_items, "index_inbox_items_open_by_subject")
    assert db.index_name_exists?(:jobs, "index_jobs_one_live_solution_per_revision")
    refute db.column_exists?(:mentions, :entry_outcome)
    check = db.select_value("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'seat_capabilities_kind'")
    assert_includes check, "image_tool", "FR-038: the restore lets a seat declare an image tool"
    ending = db.select_value("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'mention_attempts_ending_kind'")
    assert_includes ending, "failed", "FR-128: the restore lets a seat end its attempt as failed"
    kinds = db.select_value("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'task_tags_kind'")
    assert_includes kinds, "wait", "FR-222: the restore lets a task carry a Wait tag"
  end

  # A dump carries the schema of the day it was made, and the replay test
  # runs with today's code: without the migrations in between, no dump
  # made before the newest of them could be restored.
  test "a dump made before the newest migration is migrated in the staging database and passes the replay test" do
    assert_equal NEWEST_MIGRATION, migration_versions.max, "name the newest migration here, and how to take it back"
    assert_equal STEP_REPAIR_MIGRATION, Leverage::StepRepair::MIGRATION
    # The shared test database may contain many unrelated owners from other
    # committing tests. Build the historical install in its own database.
    source = "#{@scratch}_source"
    out, status = Open3.capture2e(tool_env, "createdb", *tool_args, "--maintenance-db=postgres", source)
    assert status.success?, out
    out, status = Open3.capture2e(tool_env, "psql", *tool_args, "--dbname", source, "--quiet", "--set",
      "ON_ERROR_STOP=1", "--file", Rails.root.join("db/structure.sql").to_s)
    assert status.success?, out
    walk, walked, path = on_database(source) do
      built = Walk.new(seed: 606).run
      run = B.run!(folder: @folder, keep: 14)
      [ built, events_of(built.workspace_id), File.join(@folder, run.file_name) ]
    end
    earlier = dump_changed_by(path, BEFORE_NEWEST_MIGRATION)
    listed, = Open3.capture2e(tool_env, "pg_restore", "--schema-only", "--table=tasks", "--file=-", earlier)
    refute_includes listed, "imaginarium_entry_id", "the earlier dump has no such column"

    out, = capture_io { B.restore(earlier, target: target(@scratch), workspace_id: walk.workspace_id) }

    assert_match(/workspace #{walk.workspace_id}: #{walked.size} events, replay ok, audit ok/, out)
    on_database(@scratch) do
      assert_directing_schema_restored
      assert_includes migration_versions, RUN_SPEND_CEILING_MIGRATION
      refute_empty Credential.all
      assert_equal Credential.all.map { |row| Leverage::Providers.single_login?(row.provider) }, Credential.all.map(&:single_login),
        "FR-064: the restore sets single_login from the descriptors"
      assert_includes migration_versions, SINGLE_LOGIN_MIGRATION
      assert_includes migration_versions, RUN_SPEND_CEILING_MIGRATION
      assert_includes ActiveRecord::Base.lease_connection.columns("credentials").map(&:name), "run_spend_ceiling"
      assert_includes ActiveRecord::Base.lease_connection.columns("actions").map(&:name), "image_digest"
      assert_includes ActiveRecord::Base.lease_connection.columns("reviews").map(&:name), "snapshot_hash"
      assert_includes migration_versions, IMAGINARIUM_CATALOG_MIGRATION
      assert_includes migration_versions, ADOPTION_LIMIT_MIGRATION
      assert_includes migration_versions, LEASE_BUDGET_MIGRATION
      assert_includes migration_versions, HOSTED_BINDING_MIGRATION
      assert_includes migration_versions, AGENT_RESTART_MIGRATION
      assert_includes ActiveRecord::Base.lease_connection.columns("seats").map(&:name), "run_restart_attempts"
      assert_includes ActiveRecord::Base.lease_connection.columns("seats").map(&:name), "added_by_seat_id"
      assert_includes migration_versions, STEP_REPAIR_MIGRATION
      assert_includes migration_versions, COMMENTS_MIGRATION
      assert_includes migration_versions, IMAGINARIUM_SOURCE_MIGRATION
      assert ActiveRecord::Base.lease_connection.table_exists?(:comments)
      assert_includes ActiveRecord::Base.lease_connection.columns("users").map(&:name), "hosted_account_id"
      assert_includes ActiveRecord::Base.lease_connection.columns("tasks").map(&:name), "imaginarium_entry_id"
      assert_equal without_xact_id(walked), without_xact_id(events_of(walk.workspace_id))
      assert privilege?("tasks", "UPDATE"), "the grants follow the migrations"
      refute privilege?("events", "UPDATE")
      assert privilege?("imaginarium_catalogs", "SELECT")
      refute privilege?("imaginarium_catalogs", "INSERT")
      assert_equal 32, ImaginariumCatalog.find(1).document.fetch("entries").size
      identity = { id: SecureRandom.uuid, email_address: "verified@example.test", email_verified: true }
      with_hosted(identity: identity) do
        http = ActionDispatch::Integration::Session.new(Rails.application)
        http.post "/v1/owner/hosted_session", params: { local_password: Scenario::PASSWORD }, headers: {
          "Authorization" => "Bearer lwg_#{SecureRandom.urlsafe_base64(32, false)}", "Idempotency-Key" => SecureRandom.uuid
        }, as: :json
        assert_equal 200, http.response.status, http.response.body
        assert_equal walk.workspace_id, User.sole.workspace_id
        assert_equal identity[:id], User.sole.hosted_account_id
        assert_equal "workspace.hosted_account_bound", Event.order(:seq).last.type
        assert_empty Leverage::Replay.diff(walk.workspace_id)
        assert_empty Leverage::LogAudit.call(walk.workspace_id)
      end
    end
    assert_equal @original, ActiveRecord::Base.connection_db_config, "the restore gives the connection back"
    on_database(source) do
      assert_empty Leverage::Replay.diff(walk.workspace_id), "the source database's own models read its columns as before"
    end
  end

  # A runtime stage never takes a migration back, and runs only the
  # migrations that come after all of the dump's: a dump made by a later
  # version, one naming a migration this version does not have, or one
  # missing an earlier migration is refused before anything is staged.
  test "runtime staging refuses a later, foreign or incomplete migration set and needs an unused destination" do
    source = "#{@scratch}_source"
    create_database_from_schema(source)
    walk, file = on_database(source) do
      walk = Walk.new(seed: 608).run
      BackupRun.create!(file_name: "leverage-20261201T000000000Z.dump", ran_at: Time.current, bytes: 1)
      [ walk, File.join(@folder, B.run!(folder: @folder, keep: 14).file_name) ]
    end
    options = { target: target(@scratch), workspace_id: walk.workspace_id, stage_runtime: true }

    { "newer" => [ "INSERT INTO schema_migrations (version) VALUES ('29991231235959')", /later version.*29991231235959/ ],
      "foreign" => [ "INSERT INTO schema_migrations (version) VALUES ('20261202999999')", /20261202999999, which this version does not have/ ],
      "incomplete" => [ "DELETE FROM schema_migrations WHERE version = '#{STEP_REPAIR_MIGRATION}'", /lacks the migration #{STEP_REPAIR_MIGRATION}/ ]
    }.each do |name, (statement, message)|
      changed = dump_changed_by(file, statement, name: name)
      _out, err, status = bin_restore(@scratch, changed, "--stage-runtime")
      refute status.success?, name
      assert_match message, err
      refute database_exists?(@scratch)
      assert_empty restoring_databases.grep(/#{B::STAGING}/), "#{name}: no staging database is left behind"
    end

    error = assert_raises(B::Refused) { B.restore(file, **options, replace: true) }
    assert_match(/cannot replace/, error.message)
    _out, err, status = bin_restore(@scratch, file, "--stage-runtime")
    assert status.success?, err
    on_database(@scratch) do
      assert_empty Leverage::Replay.diff(walk.workspace_id)
      assert_empty BackupRun.all
      assert B.due?
    end
    on_database(source) { refute_empty BackupRun.all }
    error = assert_raises(B::Refused) { B.restore(file, **options) }
    assert_match(/already exists/, error.message)
    on_database(@scratch) { assert_empty Leverage::Replay.diff(walk.workspace_id) }
  end

  # v0.1.0-beta.8, the last Docker beta, has exactly the migrations before
  # this one, the same files as here: 43, up to AllowFailedMentionAttemptEnding.
  CREATE_TASK_RUNS_MIGRATION = "20261204120000".freeze

  # A database made by this version's migrations up to and including
  # version, as an install of that release made it.
  def create_database_migrated_to(name, version)
    out, status = Open3.capture2e(tool_env, "createdb", *tool_args, "--maintenance-db=postgres", name)
    assert status.success?, out
    on_database(name) do
      pool = ActiveRecord::Base.connection_pool
      context = ActiveRecord::MigrationContext.new(Rails.application.paths["db/migrate"].existent,
        pool.schema_migration, pool.internal_metadata)
      ActiveRecord::Migration.suppress_messages { context.migrate(version.to_i) }
    end
  ensure
    ActiveRecord::Base.descendants.each(&:reset_column_information)
  end

  # The public app's import of a beta.8 workspace (bin/restore as
  # scripts/runtime-prototype/native/runtime.rb runs it): the staged copy
  # runs the migrations beta.8 lacks, passes the replay test and stays
  # closed until the beta hands off. The beta's own database is left as it
  # was.
  test "a beta.8 workspace, at every migration before CreateTaskRuns, imports through the runtime handoff and is migrated" do
    known = ActiveRecord::Base.connection_pool.migration_context.migrations.map { |migration| migration.version.to_s }.sort
    beta8 = known.take_while { |version| version < CREATE_TASK_RUNS_MIGRATION }
    assert_equal [ 43, FAILED_MENTION_ENDING_MIGRATION ], [ beta8.size, beta8.last ]
    assert_equal CREATE_TASK_RUNS_MIGRATION, known[43], "the first migration beta.8 lacks"
    source = "#{@scratch}_beta8"
    create_database_migrated_to(source, beta8.last)
    ids, marks, walked, file = on_database(source) do
      assert_equal beta8, migration_versions.sort
      refute ActiveRecord::Base.lease_connection.table_exists?(:task_runs)
      ids = [ 722, 723 ].map { |seed| Walk.new(seed: seed).run.workspace_id }.sort
      marks = ids.map { |id| { "id" => id, "count" => Event.where(workspace_id: id).count, "last" => Event.where(workspace_id: id).maximum(:seq) } }
      [ ids, marks, ids.to_h { |id| [ id, events_of(id) ] }, File.join(@folder, B.run!(folder: @folder, keep: 14).file_name) ]
    end
    ActiveRecord::Base.descendants.each(&:reset_column_information)
    checkpoint = File.join(@folder, "fenced.json")
    receipt = File.join(@folder, "receipt.json")

    profile_json, err, status = bin_restore(@scratch, "--target-profile")
    assert status.success?, err
    profile = JSON.parse(profile_json)
    assert_equal known, profile.fetch("migrations"), "the app checks the beta's migrations against these before it stops the beta"
    assert_equal Digest::SHA256.hexdigest(known.join("\n") + "\n"), profile.fetch("schema")
    proof = { version: 1, phase: "fenced", generation: SecureRandom.hex(32), target: profile,
              sha256: Digest::SHA256.file(file).hexdigest, workspaces: marks }
    File.write(checkpoint, JSON.generate(proof))
    out, err, status = bin_restore(@scratch, file, "--stage-runtime", "--source-checkpoint", checkpoint, "--stage-receipt", receipt)
    assert status.success?, err
    ids.each { |id| assert_match(/workspace #{id}: #{walked.fetch(id).size} events, replay ok, audit ok/, out) }
    assert_raises(PG::ConnectionBad) { PG.connect(host: config[:host], port: config[:port], user: config[:username],
      password: config[:password], dbname: @scratch) }
    File.write(checkpoint, JSON.generate(proof.merge(phase: "handed-off", destination: JSON.parse(File.read(receipt)))))
    _out, err, status = bin_restore(@scratch, "--enable-handoff", checkpoint)
    assert status.success?, err

    on_database(@scratch) do
      assert_equal known, migration_versions.sort, "the staged copy ran every migration beta.8 lacks"
      assert ActiveRecord::Base.lease_connection.table_exists?(:task_runs)
      assert privilege?("task_runs", "SELECT"), "the grants follow the migrations"
      ids.each do |id|
        assert_equal without_xact_id(walked.fetch(id)), without_xact_id(events_of(id))
        assert_empty Leverage::Replay.diff(id)
        assert_empty Leverage::LogAudit.call(id)
      end
    end
    on_database(source) { assert_equal beta8, migration_versions.sort, "the beta's database is left as it was" }
  ensure
    ActiveRecord::Base.descendants.each(&:reset_column_information)
  end

  test "installed cutover verifies the archive and all frozen workspace watermarks before publishing" do
    source = "#{@scratch}_source"
    create_database_from_schema(source)
    file, marks = on_database(source) do
      workspaces = [ 718, 719 ].map { |seed| Walk.new(seed: seed).run.workspace_id }.sort
      marks = workspaces.map do |id|
        events = Event.where(workspace_id: id)
        { "id" => id, "count" => events.count, "last" => events.maximum(:seq) }
      end
      [ File.join(@folder, B.run!(folder: @folder, keep: 14).file_name), marks ]
    end
    checkpoint = File.join(@folder, "state.json")
    receipt = File.join(@folder, "receipt.json")
    profile_json, err, status = bin_restore(@scratch, "--target-profile")
    assert status.success?, err
    proof = { version: 1, phase: "fenced", generation: SecureRandom.hex(32), target: JSON.parse(profile_json),
              sha256: Digest::SHA256.file(file).hexdigest, workspaces: marks }
    stage = [ file, "--stage-runtime", "--source-checkpoint", checkpoint, "--stage-receipt", receipt ]
    _out, err, status = bin_restore(@scratch, *stage)
    refute status.success?
    assert_match(/could not be read/, err)
    _out, err, status = bin_restore(@scratch, file, "--source-checkpoint", checkpoint)
    refute status.success?
    assert_match(/Usage:/, err)
    [ [ { sha256: "0" * 64 }, /archive digest/ ],
      [ { phase: "exported" }, /source fence/ ],
      [ { target: proof[:target].merge("schema" => "0" * 64) }, /migrations changed/ ],
      [ { target: proof[:target].merge("build" => "another-build") }, /another destination/ ],
      [ { workspaces: [] }, /watermarks/ ],
      [ { workspaces: marks.drop(1) }, /watermarks/ ],
      [ { workspaces: marks + [ marks.last.merge("id" => SecureRandom.uuid) ] }, /watermarks/ ],
      [ { workspaces: [ marks.first.merge("last" => marks.first["last"] - 1) ] }, /watermarks/ ] ].each do |change, message|
      File.write(checkpoint, JSON.generate(proof.merge(change)))
      _out, err, status = bin_restore(@scratch, *stage)
      refute status.success?
      assert_match message, err
      refute database_exists?(@scratch)
      refute_path_exists receipt
      assert_equal [ source ], restoring_databases
    end
    File.write(checkpoint, JSON.generate(proof))
    _out, err, status = bin_restore(@scratch, *stage)
    assert status.success?, err
    destination = JSON.parse(File.read(receipt))
    assert_equal proof[:sha256], destination["sha256"]
    assert_equal proof[:generation], destination["generation"]
    assert_equal @scratch, destination["database"]
    File.unlink(receipt) # Publication completed, the operator never received the result.
    _out, err, status = bin_restore(@scratch, *stage)
    assert status.success?, err
    assert_equal destination, JSON.parse(File.read(receipt))
    enable = [ "--enable-handoff", checkpoint ]
    [ proof, proof.merge(phase: "cancelled"),
      proof.merge(phase: "handed-off", generation: SecureRandom.hex(32), destination: destination),
      *%w[system_identifier database build stage_id].map { |field|
        proof.merge(phase: "handed-off", destination: destination.merge(field => "another-target"))
      } ].each do |invalid|
      File.write(checkpoint, JSON.generate(invalid))
      _out, _err, status = bin_restore(@scratch, *enable)
      refute status.success?
      assert_raises(PG::ConnectionBad) { PG.connect(host: config[:host], port: config[:port], user: config[:username],
        password: config[:password], dbname: @scratch) }
    end
    File.write(checkpoint, JSON.generate(proof.merge(phase: "handed-off", destination: destination)))
    2.times do
      _out, err, status = bin_restore(@scratch, *enable)
      assert status.success?, err
    end
    on_database(@scratch) { marks.each { |row| assert_empty Leverage::Replay.diff(row["id"]) } }
  end

  test "a long runtime destination is never visible while its dump is being staged" do
    walk = Walk.new(seed: 609).run
    file = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    long_name = @scratch.ljust(63, "x")
    saw_destination = false
    spawner = lambda do |env, argv, **redirects|
      saw_destination ||= database_exists?(long_name) if argv.first == "pg_restore" && argv.include?("--section=data")
      B::SPAWN.call(env, argv, **redirects)
    end
    capture_io { B.restore(file, target: target(long_name), workspace_id: walk.workspace_id, stage_runtime: true, spawner: spawner) }
    refute saw_destination
    on_database(long_name) { assert_empty Leverage::Replay.diff(walk.workspace_id) }
  end

  test "a database created during runtime staging survives publication" do
    walk = Walk.new(seed: 610).run
    file = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    competitor = nil
    spawner = lambda do |env, argv, **redirects|
      competitor = scratch_with_a_task if argv.first == "pg_restore" && argv.include?("--section=post-data")
      B::SPAWN.call(env, argv, **redirects)
    end

    error = assert_raises(B::Refused) do
      capture_io { B.restore(file, target: target(@scratch), workspace_id: walk.workspace_id, stage_runtime: true, spawner: spawner) }
    end
    on_database(@scratch) { assert_equal "Changed after the dump", Task.find(competitor.id).title }
    staged = restoring_databases.excluding(@scratch).sole
    assert_includes error.message, staged
    assert_match(/appeared during staging/, error.message)
    on_database(staged) { assert_empty Leverage::Replay.diff(walk.workspace_id) }
  end

  test "an interrupted runtime restore discards only its incomplete staging database" do
    walk = Walk.new(seed: 611).run
    file = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    spawner = lambda do |env, argv, **redirects|
      raise Interrupt if argv.first == "pg_restore" && argv.include?("--section=post-data")
      B::SPAWN.call(env, argv, **redirects)
    end
    assert_raises(Interrupt) do
      B.restore(file, target: target(@scratch), workspace_id: walk.workspace_id, stage_runtime: true, spawner: spawner)
    end
    assert_empty restoring_databases
  end

  test "a staging name taken by another restore is never cleaned up by this one" do
    walk = Walk.new(seed: 612).run
    file = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    occupied = nil
    spawner = lambda do |env, argv, **redirects|
      if argv.first == "createdb"
        occupied = argv.last
        output, status = Open3.capture2e(env, *argv)
        assert status.success?, output
      end
      B::SPAWN.call(env, argv, **redirects)
    end
    assert_raises(B::Failed) do
      B.restore(file, target: target(@scratch), workspace_id: walk.workspace_id, stage_runtime: true, spawner: spawner)
    end
    assert_equal [ occupied ], restoring_databases
  end

  # This version's code cannot replay a log whose schema it has never
  # seen, and it has no migration that goes back.
  test "a dump made by a later version is refused, and the database is left as it was" do
    walk = Walk.new(seed: 607).run
    run = B.run!(folder: @folder, keep: 14)
    later = dump_changed_by(File.join(@folder, run.file_name),
      "INSERT INTO schema_migrations (version) VALUES ('29991231235959')")
    task = scratch_with_a_task

    error = assert_raises(B::Failed) do
      capture_io { B.restore(later, target: target(@scratch), replace: true, workspace_id: walk.workspace_id) }
    end

    assert_match(/later version/, error.message)
    assert_includes error.message, "29991231235959"
    assert_equal [ @scratch, "#{@scratch}_earlier" ], restoring_databases.sort, "no staging database is left behind"
    on_database(@scratch) { assert_equal "Changed after the dump", Task.find(task.id).title }
  end

  test "the trace this test commits leaves no id that a later trace run in the same database meets" do
    committed = committed_trace
    assert_empty committed.failures, committed.failures.join("\n")

    ActiveRecord::Base.transaction do
      later = TraceRunner.new("09-core-loop-no-rules").run
      assert_empty later.failures, later.failures.join("\n")
      refute_equal committed.workspace_id, later.workspace_id
      raise ActiveRecord::Rollback
    end
  end

  test "bin/restore over a database that holds events exits non-zero without --replace and changes nothing" do
    scenario.task(state: "backlog")
    run = B.run!(folder: @folder, keep: 14)
    path = File.join(@folder, run.file_name)
    before = log_figures
    assert_operator before.first, :>, 0

    _out, err, status = bin_restore(@original.database, path)

    refute status.success?, "bin/restore replaced a log without --replace"
    assert_match(/events/, err)
    assert_match(/--replace/, err)
    assert database_exists?(@original.database)
    assert_equal before, log_figures
    assert_raises(B::Refused) { B.restore(path) }
    assert_equal before, log_figures
  end

  # A dump cannot know what was revoked after it was made: an owner signed
  # out, an agent removed or given a new token, a helper started again. So
  # the restore ends every bearer token the dump holds, of every kind, and
  # no agent the app runs is started again without the owner's Start
  # (question 47). The log is not touched, so the replay test still passes.
  test "a restore ends every owner session, seat token and helper token the dump holds, and starts no agent" do
    walk = Walk.new(seed: 47).run
    id = walk.workspace_id
    local = walk.scenario.owner_session
    hosted = walk.scenario.owner_session
    hosted.update!(expires_at: 7.days.from_now)
    seats = Seat.where(workspace_id: id).order(:created_at, :id).to_a
    assert_operator seats.size, :>=, 2, walk.to_s
    tokens = seats.to_h { |seat| [ seat.id, Leverage::Tokens.issue(:seat) ] }
    seats.each { |seat| seat.update!(token_hash: Leverage::Tokens.digest(tokens.fetch(seat.id)), wanted_running: true) }
    helper_token = Leverage::Tokens.issue(:helper)
    Helper.where(workspace_id: id).update_all(token_hash: Leverage::Tokens.digest(helper_token))
    owner_token = walk.scenario.token_for(local)
    assert Leverage::Tokens.find(owner_token, kind: :owner), "the local session signs in before the dump"
    # An app-run seat whose automatic restart was queued when the dump was
    # made: the request row and the attempt count stay, for the log.
    app_run = seats.find { |seat| seat.credential_id && !seat.removed_at }
    assert app_run, walk.to_s
    restart = HelperRequest.create!(workspace_id: id, kind: "start_seat", seat_id: app_run.id,
      credential_id: app_run.credential_id, state: "queued", requested_at: Time.current, params: {})
    app_run.update!(run_state: "stopped", run_stop_reason: "error", run_restart_request_id: restart.id,
      run_restart_due_at: 1.minute.from_now)
    walked = events_of(id)

    run = B.run!(folder: @folder, keep: 14)
    out, = capture_io { B.restore(File.join(@folder, run.file_name), target: target(@scratch), workspace_id: id) }

    assert_match(/workspace #{id}: #{walked.size} events, replay ok, audit ok/, out)
    on_database(@scratch) do
      assert_equal without_xact_id(walked), without_xact_id(events_of(id)), "the log is restored as it was"
      refute Session.exists?(local.id), "a source build's session signed out after the dump is not revived"
      refute Session.exists?(hosted.id)
      assert_nil Leverage::Tokens.find(owner_token, kind: :owner)
      seats.each do |seat|
        restored = Seat.find(seat.id)
        assert_nil restored.token_hash, "#{seat.name}: its token ends, as Remove ends it"
        refute restored.wanted_running, "#{seat.name}: no restored agent starts without the owner's Start"
        assert_nil Leverage::Tokens.find(tokens.fetch(seat.id), kind: :seat)
      end
      assert Helper.exists?(workspace_id: id)
      assert_nil Leverage::Tokens.find(helper_token, kind: :helper), "the app issues the helper a new token at its start"
      restored = Seat.find(app_run.id)
      assert_nil restored.run_restart_request_id, "a restart queued before the dump is not this seat's any more"
      assert_nil restored.run_restart_due_at
      assert HelperRequest.exists?(restart.id), "the request row stays, for the log"
      assert_empty Leverage::Replay.diff(id)

      # The app starts the helper, the owner starts the agent, and the
      # helper starts again before it picks that start up: the agent still
      # gets a start, and is never left waiting on the restored restart.
      owner = User.find_by!(workspace_id: id)
      apply = lambda do |name, params|
        outcome = T.apply(T::Request.new(command: name, workspace_id: id, caller_kind: "owner", caller_id: owner.id,
          key: "after-restore-#{SecureRandom.hex(4)}", request_hash: SecureRandom.hex(32), params: params))
        assert outcome.completed?, "#{name} was #{outcome.outcome}"
      end
      apply.call("issue_helper_token", "name" => "Made-up Mac")
      apply.call("start_seat", "id" => app_run.id)
      apply.call("issue_helper_token", "name" => "Made-up Mac")
      refute Leverage::SeatRestarts.recovering?(Seat.find(app_run.id))
      assert HelperRequest.where(seat_id: app_run.id, kind: "start_seat", state: %w[queued picked_up]).exists?,
        "the owner's Start is not lost to the restored restart"
    end
  end

  test "a restore over a restored log needs --replace, and with it replaces the log" do
    walk = Walk.new(seed: 32).run
    task = Task.where(workspace_id: walk.workspace_id).first
    assert task, walk.to_s
    run = B.run!(folder: @folder, keep: 14)
    path = File.join(@folder, run.file_name)
    capture_io { B.restore(path, target: target(@scratch), workspace_id: walk.workspace_id) }

    _out, err, status = bin_restore(@scratch, path)
    refute status.success?
    assert_match(/--replace/, err)
    assert_raises(B::Refused) { B.restore(path, target: target(@scratch), workspace_id: walk.workspace_id) }

    on_database(@scratch) { Task.where(id: task.id).update_all(title: "Changed after the dump") }
    capture_io { B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id) }
    on_database(@scratch) { assert_equal task.title, Task.find(task.id).title }
  end

  # A walk's workspace (its whole log is the engine's) with every rule off,
  # in which a promoted Imaginarium idea reached its first working step
  # while the step tracker read criteria the old way: the rows a database
  # held before the tracker read task.created's criteria (FR-039).
  def workspace_with_old_idea_steps
    walk = Walk.new(seed: 77, steps: 0).run
    id = walk.workspace_id
    owner = walk.scenario.owner
    builder = Seat.where(workspace_id: id, role: "builder", credential_id: nil).order(:created_at, :id).first
    calls = 0
    apply = lambda do |name, caller, params|
      kind = caller.is_a?(User) ? "owner" : "seat"
      outcome = T.apply(T::Request.new(command: name, workspace_id: id, caller_kind: kind, caller_id: caller.id,
        key: "old-steps-#{calls += 1}", request_hash: Digest::SHA256.hexdigest(JSON.generate(params)), params: params))
      assert outcome.completed?, "#{name} was #{outcome.outcome}"
      outcome
    end
    Rule.where(workspace_id: id, enabled: true).each { |rule| apply.call("disable_rule", owner, "id" => rule.id) }
    assert Leverage::Timers.apply_workspace(id, "install_imaginarium_project", at: Time.current).completed?
    criteria = [ { "text" => "It opens on the Mac.", "kind" => "build" }, { "text" => "Tasks are kept.", "kind" => "build" },
                 { "text" => "A second agent reviews the work", "kind" => "review" } ]
    with_the_old_step_tracker do
      task = Task.find(apply.call("add_task", owner, "title" => "Pocket to-do", "details" => "A made-up checklist.",
        "state" => "ideas", "criteria" => criteria,
        "imaginarium" => { "entry_id" => "pocket-to-do", "catalog_version" => 1 }).result.fetch("task_id"))
      apply.call("promote", owner, "id" => task.id)
      apply.call("complete_contract", owner, "id" => task.id, "title" => "Pocket to-do",
        "details" => "A made-up checklist.", "criteria" => criteria, "actions" => [], "minimum_strength_rank" => nil,
        "budget_cap" => nil, "work_reference" => nil)
      apply.call("claim", builder, {})
      apply.call("acknowledge_briefing", builder, "id" => task.id,
        "briefing_hash" => Leverage::Briefing.hash_for(task.reload, seat: builder))
    end
    id
  end

  def without_the_step_repair_migration
    version = ActiveRecord::Base.lease_connection.quote(Leverage::StepRepair::MIGRATION)
    ActiveRecord::Base.lease_connection.execute("DELETE FROM schema_migrations WHERE version = #{version}")
    yield
  ensure
    ActiveRecord::Base.establish_connection(@original)
    ActiveRecord::Base.lease_connection.execute(
      "INSERT INTO schema_migrations (version) VALUES (#{version}) ON CONFLICT DO NOTHING"
    )
  end

  # The steps of a promoted Imaginarium idea stored before the tracker read
  # task.created's criteria fail the replay test. A dump made before the
  # migration that repairs them is repaired in the restored copy, before
  # the replay test; a dump made after it is held to the replay test as it
  # is.
  test "a dump made before the step repair is repaired in the restored copy, and a later one is not" do
    workspace_id = workspace_with_old_idea_steps
    refute_empty Leverage::Replay.diff(workspace_id), "the old rows differ from the log's"
    later = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    earlier = without_the_step_repair_migration { File.join(@folder, B.run!(folder: @folder, keep: 14).file_name) }

    error = nil
    capture_io { error = assert_raises(B::Failed) { B.restore(later, target: target(@scratch), workspace_id: workspace_id) } }
    assert_match(/replay test/, error.message)
    refute database_exists?(@scratch)

    out, = capture_io { B.restore(earlier, target: target(@scratch), workspace_id: workspace_id) }

    assert_match(/workspace #{workspace_id}: \d+ events, replay ok, audit ok/, out)
    on_database(@scratch) { assert_empty Leverage::Replay.diff(workspace_id) }
  ensure
    # This worker's database keeps the workspace: its rows are repaired, so
    # that no later test finds them.
    Leverage::StepRepair.call
  end

  # The shortest beginning of a dump whose list pg_restore still reads:
  # the dump cut just after its table of contents, with none of its data.
  def list_only_length(path)
    bytes = File.binread(path)
    low = 0
    high = bytes.bytesize
    probe = File.join(@folder, "probe.dump")
    while low < high
      middle = (low + high) / 2
      File.binwrite(probe, bytes.byteslice(0, middle))
      _out, status = Open3.capture2e(tool_env, "pg_restore", "--list", probe)
      status.success? ? high = middle : low = middle + 1
    end
    File.delete(probe)
    low
  end

  def restoring_databases
    ActiveRecord::Base.lease_connection.select_values(
      ActiveRecord::Base.sanitize_sql([ "SELECT datname FROM pg_database WHERE datname LIKE ?", "#{@scratch}%" ])
    )
  end

  # Review: --replace dropped the database before pg_restore had read the
  # dump, so a dump that could not be restored left no database at all.
  test "a restore with --replace from a dump that cannot be restored leaves the database as it was (review)" do
    scenario.task(state: "backlog")
    run = B.run!(folder: @folder, keep: 14)
    path = File.join(@folder, run.file_name)
    # The database the restore would replace: made from the schema, with
    # one task of its own.
    Open3.capture2e(tool_env, "createdb", *tool_args, "--maintenance-db=postgres", @scratch).then do |out, status|
      assert status.success?, out
    end
    out, status = Open3.capture2e(tool_env, "psql", *tool_args, "--dbname", @scratch, "--quiet", "--set",
      "ON_ERROR_STOP=1", "--file", Rails.root.join("db/structure.sql").to_s)
    assert status.success?, out
    task = on_database(@scratch) { Scenario.new.task(state: "backlog", title: "Changed after the dump") }

    garbage = File.join(@folder, "leverage-garbage.dump")
    File.write(garbage, "not a dump at all")
    truncated = File.join(@folder, "leverage-truncated.dump")
    File.binwrite(truncated, File.binread(path).byteslice(0, list_only_length(path)))
    _list, listed = Open3.capture2e(tool_env, "pg_restore", "--list", truncated)
    assert listed.success?, "the truncated dump keeps its list, so only the restore itself can find the loss"

    [ garbage, truncated ].each do |bad|
      assert_raises(B::Failed, bad) do
        capture_io { B.restore(bad, target: target(@scratch), replace: true) }
      end
      assert database_exists?(@scratch), "#{bad}: the database is still there"
      on_database(@scratch) { assert_equal "Changed after the dump", Task.find(task.id).title, bad }
      assert_equal [ @scratch ], restoring_databases, "#{bad}: no database is left behind"
    end
  end

  # The schema with one task of its own, at @scratch: the database a
  # restore with --replace would replace.
  def scratch_with_a_task
    create_database_from_schema(@scratch)
    on_database(@scratch) { Scenario.new.task(state: "backlog", title: "Changed after the dump") }
  end

  def create_database_from_schema(name)
    Open3.capture2e(tool_env, "createdb", *tool_args, "--maintenance-db=postgres", name).then do |out, status|
      assert status.success?, out
    end
    out, status = Open3.capture2e(tool_env, "psql", *tool_args, "--dbname", name, "--quiet", "--set",
      "ON_ERROR_STOP=1", "--file", Rails.root.join("db/structure.sql").to_s)
    assert status.success?, out
  end

  # Second review: only a Failed dropped the staging database, so an error
  # of another kind in the steps run on it (the grants' SQL, the
  # connection) left it behind.
  test "a restore whose grants raise an ActiveRecord error removes the staging database and raises Failed (second review)" do
    run = B.run!(folder: @folder, keep: 14)
    path = File.join(@folder, run.file_name)
    B.load_tasks
    original = DbGrants.method(:apply)
    DbGrants.define_singleton_method(:apply) do |*|
      raise ActiveRecord::StatementInvalid, "made-up failure of the grants"
    end
    error = begin
      assert_raises(B::Failed) { capture_io { B.restore(path, target: target(@scratch)) } }
    ensure
      DbGrants.define_singleton_method(:apply, original)
    end
    assert_match(/StatementInvalid/, error.message)
    assert_empty restoring_databases, "no staging database is left behind"
    assert_equal @original, ActiveRecord::Base.connection_db_config, "the restore gives the connection back"
  end

  # The live database is set aside and the restored copy takes its name in
  # one transaction, and the set-aside copy is dropped only after that
  # commits. Before this, --replace dropped the live database and then
  # renamed the restored copy, so between the two no database had the
  # live name. Each interruption below stands for the process being killed
  # at that point (an Interrupt is not a Failed, so no clean-up of the
  # restore's own runs): a database must still have the live name, and the
  # next run must leave only that one.
  test "an interruption at any step of --replace leaves a database under the live name, and the next run recovers" do
    walk = Walk.new(seed: 613).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    scratch = @scratch
    aside = /\A#{Regexp.escape(scratch)}#{B::SET_ASIDE}\h{8}\z/
    original = B.method(:rename_in)
    { "before the swap" => [ 1, nil ], "between the two renames" => [ 2, nil ],
      "after the swap, before the set-aside copy is dropped" => [ nil, aside ] }.each do |point, (rename, drop)|
      task = scratch_with_a_task
      renames = 0
      B.define_singleton_method(:rename_in) do |pg, from, to|
        raise Interrupt if (renames += 1) == rename

        original.call(pg, from, to)
      end
      spawner = lambda do |env, argv, **redirects|
        raise Interrupt if drop && dropped_by(argv)&.match?(drop)

        B::SPAWN.call(env, argv, **redirects)
      end
      begin
        assert_raises(Interrupt, point) do
          B.restore(path, target: target(scratch), replace: true, workspace_id: walk.workspace_id, spawner: spawner)
        end
      ensure
        B.define_singleton_method(:rename_in, original)
      end
      assert database_exists?(scratch), "#{point}: a database has the live name"
      swapped = drop.present?
      on_database(scratch) { assert_equal !swapped, Task.exists?(task.id), "#{point}: the live database is the #{swapped ? 'restored' : 'earlier'} one" }
      assert_operator restoring_databases.size, :>, 1, "#{point}: the interruption left a database behind"

      _out, err = capture_io do
        B.restore(path, target: target(scratch), replace: true, workspace_id: walk.workspace_id)
      end
      assert_match(/left by an interrupted restore/, err, point)
      assert_equal [ scratch ], restoring_databases, "#{point}: the next run leaves only the live database"
      on_database(scratch) do
        refute Task.exists?(task.id), "#{point}: the next run restored the dump"
        assert_empty Leverage::Replay.diff(walk.workspace_id)
      end
      Open3.capture2e(tool_env, "dropdb", *tool_args, "--maintenance-db=postgres", "--force", scratch)
    end
  end

  test "a restore with --replace drops the set-aside copy once the restored database has the live name" do
    walk = Walk.new(seed: 614).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task
    dropped = []
    spawner = lambda do |env, argv, **redirects|
      dropped << dropped_by(argv) if dropped_by(argv)
      B::SPAWN.call(env, argv, **redirects)
    end
    capture_io do
      B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id, spawner: spawner)
    end
    assert_equal [ @scratch ], restoring_databases, "neither the staging database nor the set-aside copy is left"
    assert dropped.any? { |name| name.start_with?("#{@scratch}#{B::SET_ASIDE}") }, "the set-aside copy was dropped: #{dropped}"
    refute_includes dropped, @scratch, "the live database is never dropped"
    on_database(@scratch) { refute Task.exists?(task.id) }
  end

  # A set-aside copy with no database under the live name (an earlier
  # build, or a copy renamed by hand) gets the live name back before
  # anything else, and a staging database left beside a live one is
  # dropped. Without --replace the restore is then refused, and the
  # refusal says what was done first.
  test "bin/restore gives a leftover set-aside copy the live name back and drops stale staging databases" do
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task
    aside = "#{@scratch}#{B::SET_ASIDE}0123abcd"
    staged = "#{@scratch}#{B::STAGING}89abcdef"
    psql!("postgres", %(ALTER DATABASE "#{@scratch}" RENAME TO "#{aside}"))
    create_database_from_schema(staged)

    error = assert_raises(B::Refused) { B.restore(path, target: target(@scratch)) }
    refute_match(/Nothing was changed/, error.message)
    assert_match(/gave #{aside}, set aside by an interrupted restore, its name #{@scratch} back/, error.message)
    assert_match(/dropped #{staged}/, error.message)
    assert_match(/--replace/, error.message)
    assert_equal [ @scratch ], restoring_databases
    on_database(@scratch) { assert_equal "Changed after the dump", Task.find(task.id).title }
  end

  # Review M1 (c): which of two set-aside copies is the database is for the
  # maintainer to say. Neither is renamed, and neither is dropped.
  test "with no live database and two set-aside copies, bin/restore stops, names both and renames neither" do
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    asides = [ "#{@scratch}#{B::SET_ASIDE}0123abcd", "#{@scratch}#{B::SET_ASIDE}89abcdef" ]
    asides.each { |name| create_database_from_schema(name) }

    error = assert_raises(B::Failed) { B.restore(path, target: target(@scratch), replace: true) }
    asides.each { |name| assert_includes error.message, name }
    assert_match(/None was renamed/, error.message)
    refute database_exists?(@scratch)
    assert_equal asides, restoring_databases.sort
  end

  # Review M1 (b): a staging copy that refuses connections is a runtime
  # stage that RuntimeHandoff holds until the app enables it. An ordinary
  # restore beside it leaves it alone.
  test "a held runtime stage survives an ordinary restore" do
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    scratch_with_a_task
    held = "#{@scratch}#{B::STAGING}0123abcd"
    create_database_from_schema(held)
    psql!("postgres", %(ALTER DATABASE "#{held}" ALLOW_CONNECTIONS false))

    assert_raises(B::Refused) { B.restore(path, target: target(@scratch)) }
    assert database_exists?(held), "the held stage is kept"
  end

  # Review L1: an earlier build dropped the database before the rename,
  # so a copy with its staging name may be the only one left. It is kept
  # whatever the next runs do (here one into an empty cluster, then one
  # with --replace over the database that made), and named each time.
  test "a staging copy left by an earlier build is kept by every later restore, and named" do
    walk = Walk.new(seed: 615).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    left = "#{@scratch}#{B::EARLIER_STAGING}89abcdef"
    create_database_from_schema(left)

    [ false, true ].each do |replace|
      _out, err = capture_io do
        B.restore(path, target: target(@scratch), replace: replace, workspace_id: walk.workspace_id)
      end
      assert_includes err, left, "replace: #{replace}"
      assert_match(/may be the only copy/, err)
      assert_equal [ @scratch, left ], restoring_databases.sort, "replace: #{replace}"
    end
  end

  # Review M1 (a) and L3: a swap that cannot rename the database, here
  # because a session is still connected to it, rolls back. The database
  # is as it was, the restored copy is removed and named, and the message
  # says to stop the services.
  test "a restore with --replace whose swap fails while the database is in use keeps it and removes the restored copy" do
    walk = Walk.new(seed: 616).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task
    session = PG.connect(host: config[:host], port: config[:port], user: config[:username],
      password: config[:password], dbname: @scratch)
    error = begin
      assert_raises(B::Failed) do
        B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id)
      end
    ensure
      session.close
    end

    assert_match(/#{@scratch} is in use/, error.message)
    assert_match(/Stop the API, the sweep and the backup/, error.message)
    assert_match(/#{@scratch}#{B::STAGING}\h{8} was removed/, error.message)
    assert_equal [ @scratch ], restoring_databases, "the restored copy is gone"
    on_database(@scratch) { assert_equal "Changed after the dump", Task.find(task.id).title }
  end

  # Runs the block with the reply to the swap's COMMIT lost: the swap's
  # connection raises, as with_pg does for a lost connection, after the
  # transaction has committed. With unreachable, every later connection
  # fails too, as when the server has gone away.
  def with_the_swaps_reply_lost(unreachable: false)
    with_pg = B.method(:with_pg)
    rename_in = B.method(:rename_in)
    staged = false
    lost = false
    B.define_singleton_method(:rename_in) do |pg, from, to|
      staged ||= from.include?(B::STAGING)
      rename_in.call(pg, from, to)
    end
    B.define_singleton_method(:with_pg) do |target, database, &block|
      raise B::Failed, "could not reach #{database}: made-up server gone" if lost && unreachable

      result = with_pg.call(target, database, &block)
      if staged && !lost
        lost = true
        raise B::Failed, "could not reach #{database}: made-up lost reply to COMMIT"
      end
      result
    end
    yield
  ensure
    B.define_singleton_method(:with_pg, with_pg)
    B.define_singleton_method(:rename_in, rename_in)
  end

  # ADR 0038's review: a swap whose COMMIT reply was lost may have
  # committed. The restore looks for the set-aside copy before it reports:
  # there, the swap committed, and the restore finishes.
  test "a restore with --replace whose reply to COMMIT is lost finds the swap committed and finishes" do
    walk = Walk.new(seed: 620).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task

    _out, err = capture_io do
      with_the_swaps_reply_lost do
        B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id)
      end
    end
    assert_match(/made-up lost reply to COMMIT/, err)
    assert_equal [ @scratch ], restoring_databases, "the set-aside copy was dropped, as after any swap"
    on_database(@scratch) { refute Task.exists?(task.id), "the restored database has the live name" }
  end

  # When the server cannot be reached to look, the outcome is unknown: the
  # restore says so, never that the database was kept as it was, and no
  # later bin/restore drops the set-aside copy, which may be the earlier
  # database.
  test "a restore with --replace whose COMMIT reply is lost with the server reports the outcome as unknown, and keeps the set-aside copy" do
    walk = Walk.new(seed: 621).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task

    error = assert_raises(B::Failed) do
      capture_io do
        with_the_swaps_reply_lost(unreachable: true) do
          B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id)
        end
      end
    end
    assert_match(/outcome of the swap is unknown/, error.message)
    refute_match(/kept as it was/, error.message)
    aside = restoring_databases.find { |name| name.start_with?("#{@scratch}#{B::SET_ASIDE}") }
    assert aside, "the swap committed, so the earlier database is set aside"
    assert_includes error.message, "#{@scratch}#{B::SET_ASIDE}"
    on_database(aside) { assert Task.exists?(task.id), "the set-aside copy is the earlier database" }

    refused = assert_raises(B::Refused) { capture_io { B.restore(path, target: target(@scratch)) } }
    assert_includes refused.message, aside, "the refusal names the copy it kept"
    capture_io { B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id) }
    assert database_exists?(aside), "no later bin/restore drops the unconfirmed set-aside copy"
    assert_equal [ @scratch, aside ].sort, restoring_databases.sort
  end

  # Review of #468: the look at the catalog waits for the swap's server
  # session to end, so it never reads from before a commit still under way.
  # A session that outlives the wait is an unknown outcome, not a guess.
  test "the look at a failed swap waits for its server session to end, and gives up when it does not" do
    create_database_from_schema(@scratch)
    session = PG.connect(host: config[:host], port: config[:port], user: config[:username],
      password: config[:password], dbname: B::MAINTENANCE_DATABASE)
    backend = session.backend_pid
    aside = B.beside(target(@scratch), B::SET_ASIDE)
    staging = B.beside(target(@scratch), B::STAGING)
    ticks = [ 0.0, 0.0, 100.0 ]
    clock = -> { ticks.shift || 100.0 }

    error = assert_raises(B::Failed) do
      B.swap_committed?(target(@scratch), aside, staging, live: false, backend: backend, settle: 5, clock: clock)
    end
    assert_match(/server session #{backend} was still running after 5 s/, error.message)

    closer = Thread.new { sleep 0.5; session.close }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert B.swap_committed?(target(@scratch), aside, staging, live: false, backend: backend, settle: 20),
      "with its session ended, the target there and the staging name gone show the commit"
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :>=, 0.4, "it waited for the session"
    closer.join
  ensure
    session&.close unless session&.finished?
  end

  # With no database under the name before the swap, there is no set-aside
  # copy to find: the staging name gone and the target there show the
  # commit.
  test "a restore into no database whose reply to COMMIT is lost finds the swap committed and finishes" do
    walk = Walk.new(seed: 623).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)

    _out, err = capture_io do
      with_the_swaps_reply_lost do
        B.restore(path, target: target(@scratch), workspace_id: walk.workspace_id)
      end
    end
    assert_match(/made-up lost reply to COMMIT/, err)
    assert_match(/the swap had committed/, err)
    assert_equal [ @scratch ], restoring_databases
    on_database(@scratch) { assert_empty Leverage::Replay.diff(walk.workspace_id) }
  end

  # Review of #468: with a database under the name, only the set-aside
  # name shows the commit. A staging copy that vanished before the swap
  # (dropped by hand or by another run) makes its rename fail and the swap
  # roll back, with the target there and the staging name gone: that is
  # the database kept as it was, never a restore that finished.
  test "a restore with --replace whose staging copy vanishes before the swap reports the database kept, not restored" do
    walk = Walk.new(seed: 624).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task
    original = B.method(:rename_in)
    test = self
    B.define_singleton_method(:rename_in) do |pg, from, to|
      test.psql!("postgres", %(DROP DATABASE "#{from}")) if from.include?(B::STAGING)
      original.call(pg, from, to)
    end
    error = nil
    _out, err = capture_io do
      error = assert_raises(B::Failed) do
        B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id)
      end
    ensure
      B.define_singleton_method(:rename_in, original)
    end
    assert_match(/kept as it was/, error.message)
    refute_match(/had committed/, err)
    assert_equal [ @scratch ], restoring_databases
    on_database(@scratch) { assert Task.exists?(task.id), "the database is the earlier one" }
  end

  # A set-aside copy renamed back to the live name keeps its comment, as a
  # comment follows the database. The swap clears it, so the copy set
  # aside again is unmarked until its own commit is confirmed.
  test "the swap clears a mark the live database carries, so an unconfirmed swap leaves its copy unmarked" do
    walk = Walk.new(seed: 625).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    scratch_with_a_task
    psql!("postgres", %(COMMENT ON DATABASE "#{@scratch}" IS '#{B::CONFIRMED_ASIDE}'))
    error = assert_raises(B::Failed) do
      capture_io do
        with_the_swaps_reply_lost(unreachable: true) do
          B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id)
        end
      end
    end
    assert_match(/outcome of the swap is unknown/, error.message)
    aside = restoring_databases.find { |name| name.start_with?("#{@scratch}#{B::SET_ASIDE}") }
    capture_io { assert_raises(B::Refused) { B.restore(path, target: target(@scratch)) } }
    assert database_exists?(aside), "the copy set aside carries no mark, so it is kept"
  end

  # A connection lost before COMMIT rolls the swap back. The restore looks,
  # finds no set-aside copy, and reports the database kept as it was.
  test "a restore with --replace whose connection is lost before COMMIT finds the swap rolled back and says so" do
    walk = Walk.new(seed: 622).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task
    original = B.method(:rename_in)
    renames = 0
    B.define_singleton_method(:rename_in) do |pg, from, to|
      raise PG::UnableToSend, "made-up lost connection" if (renames += 1) == 2

      original.call(pg, from, to)
    end
    error = begin
      assert_raises(B::Failed) do
        capture_io { B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id) }
      end
    ensure
      B.define_singleton_method(:rename_in, original)
    end
    assert_match(/kept as it was/, error.message)
    assert_match(/made-up lost connection/, error.message)
    assert_equal [ @scratch ], restoring_databases, "the restored copy was removed"
    on_database(@scratch) { assert Task.exists?(task.id), "the database is the earlier one" }
  end

  # A set-aside copy that cannot be dropped does not undo a restore that
  # has already given the restored database the live name: the restore
  # succeeds, names the copy, and the next run drops it.
  test "a restore with --replace whose drop of the set-aside copy fails keeps the restored database, and the next run drops the copy" do
    walk = Walk.new(seed: 77).run
    run = B.run!(folder: @folder, keep: 14)
    path = File.join(@folder, run.file_name)
    task = scratch_with_a_task
    prefix = "#{@scratch}#{B::SET_ASIDE}"
    spawner = lambda do |env, argv, **redirects|
      if dropped_by(argv)&.start_with?(prefix)
        argv = [ "sh", "-c", "echo 'drop: made-up failure' >&2; exit 1" ]
      end
      B::SPAWN.call(env, argv, **redirects)
    end

    _out, err = capture_io do
      B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id, spawner: spawner)
    end
    assert_match(/made-up failure/, err)
    assert_includes err, prefix
    on_database(@scratch) { refute Task.exists?(task.id), "the restored database has the live name" }
    assert_equal 2, restoring_databases.size

    capture_io { assert_raises(B::Refused) { B.restore(path, target: target(@scratch)) } }
    assert_equal [ @scratch ], restoring_databases, "the next run drops the set-aside copy"
  end

  # beta.9's native workspace bundles no dropdb, so the set-aside copy of
  # every restore, and the staging copy of every upgrade, stayed behind.
  test "a restore with --replace finishes and leaves no copy with only the bundled PostgreSQL programs" do
    walk = Walk.new(seed: 617).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    task = scratch_with_a_task
    _out, err = capture_io do
      B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id, spawner: BUNDLED_ONLY)
    end
    refute_match(/could not/, err)
    assert_equal [ @scratch ], restoring_databases, "neither the staging database nor the set-aside copy is left"
    on_database(@scratch) do
      refute Task.exists?(task.id)
      assert_empty Leverage::Replay.diff(walk.workspace_id)
    end
  end

  # The message of a swap that failed said the restored copy was removed
  # even when its drop had failed too, and the copy was still there.
  test "a failed swap whose restored copy cannot be dropped names the copy as kept, not removed" do
    walk = Walk.new(seed: 618).run
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    scratch_with_a_task
    prefix = "#{@scratch}#{B::STAGING}"
    spawner = lambda do |env, argv, **redirects|
      argv = [ "sh", "-c", "echo 'drop: made-up failure' >&2; exit 1" ] if dropped_by(argv)&.start_with?(prefix)
      B::SPAWN.call(env, argv, **redirects)
    end
    session = PG.connect(host: config[:host], port: config[:port], user: config[:username],
      password: config[:password], dbname: @scratch)
    error = begin
      assert_raises(B::Failed) do
        B.restore(path, target: target(@scratch), replace: true, workspace_id: walk.workspace_id, spawner: spawner)
      end
    ensure
      session.close
    end
    staged = restoring_databases.find { |name| name.start_with?(prefix) }
    assert staged, "the restored copy is still there"
    refute_match(/was removed/, error.message)
    assert_includes error.message, "#{staged} could not be removed"
  end

  # What beta.9 left: the staging copies of its upgrades, under the earlier
  # staging name. Such a copy is dropped only when the database under the
  # live name holds every event it holds, so it cannot be the only copy;
  # one in use, one holding events the live database lacks, and names that
  # only look like it are kept. The live database is never touched.
  test "an upgrade's start drops only earlier staging copies whose events the live database holds, and logs each" do
    create_database_from_schema(@scratch)
    live = on_database(@scratch) { Walk.new(seed: 619).run.workspace_id }
    copy = ->(name) { psql!("postgres", %(CREATE DATABASE "#{name}" TEMPLATE "#{@scratch}")) }
    redundant = "#{@scratch}#{B::EARLIER_STAGING}0123abcd"
    behind = "#{@scratch}#{B::EARLIER_STAGING}4567abcd"
    ahead = "#{@scratch}#{B::EARLIER_STAGING}89abcdef"
    busy = "#{@scratch}#{B::EARLIER_STAGING}fedcba98"
    changed = "#{@scratch}#{B::EARLIER_STAGING}0a0b0c0d"
    empty = "#{@scratch}#{B::EARLIER_STAGING}1a1b1c1d"
    held = "#{@scratch}#{B::EARLIER_STAGING}2a2b2c2d"
    lookalikes = [ "#{@scratch}#{B::EARLIER_STAGING}0123abc", "#{@scratch}#{B::EARLIER_STAGING}0123abcdx" ]
    copy.call(behind)
    on_database(@scratch) { Scenario.new.task(state: "backlog") }
    [ redundant, ahead, busy, changed, held, *lookalikes ].each { |name| copy.call(name) }
    on_database(ahead) { Walk.new(seed: 621).run }
    # The same workspace and the same number of events, one of them changed.
    psql!(changed, "ALTER TABLE events DISABLE TRIGGER ALL")
    psql!(changed, "UPDATE events SET created_at = created_at + interval '1 second' " \
                   "WHERE seq = (SELECT max(seq) FROM events WHERE workspace_id = '#{live}') AND workspace_id = '#{live}'")
    create_database_from_schema(empty)
    psql!("postgres", %(ALTER DATABASE "#{held}" ALLOW_CONNECTIONS false))
    before = on_database(@scratch) { log_figures }
    session = PG.connect(host: config[:host], port: config[:port], user: config[:username],
      password: config[:password], dbname: busy)
    _out, err = begin
      capture_io { B.prepare_public_upgrade!(folder: @folder, target: target(@scratch)) }
    ensure
      session.close
    end

    assert_equal [ @scratch, ahead, busy, changed, empty, held, *lookalikes ].sort, restoring_databases.sort
    assert_match(/dropped #{redundant}/, err)
    assert_match(/dropped #{behind}/, err)
    assert_match(/#{ahead} .*its events differ from those of #{@scratch}/, err)
    assert_match(/#{changed} .*its events differ from those of #{@scratch}/, err)
    assert_match(/#{busy} .*in use/, err)
    assert_match(/#{empty} .*holds no events/, err)
    assert_match(/#{held} .*refuses connections/, err)
    lookalikes.each { |name| refute_match(/#{Regexp.escape(name)}(?!\w)/, err) }
    assert_equal before, on_database(@scratch) { log_figures }, "the live database is as it was"
    assert_empty on_database(@scratch) { Leverage::Replay.diff(live) }
    psql!("postgres", %(ALTER DATABASE "#{held}" ALLOW_CONNECTIONS true))
  end

  test "bin/restore drops an earlier staging copy whose events the live database holds, before refusing" do
    path = File.join(@folder, B.run!(folder: @folder, keep: 14).file_name)
    create_database_from_schema(@scratch)
    on_database(@scratch) { Walk.new(seed: 622).run }
    redundant = "#{@scratch}#{B::EARLIER_STAGING}0123abcd"
    psql!("postgres", %(CREATE DATABASE "#{redundant}" TEMPLATE "#{@scratch}"))
    error = assert_raises(B::Refused) { B.restore(path, target: target(@scratch), spawner: BUNDLED_ONLY) }
    assert_match(/dropped #{redundant}, left by an earlier build/, error.message)
    assert_equal [ @scratch ], restoring_databases
  end

  test "earlier staging copies not reached within the clean-up's time are kept for the next run" do
    create_database_from_schema(@scratch)
    on_database(@scratch) { Walk.new(seed: 624).run }
    redundant = "#{@scratch}#{B::EARLIER_STAGING}0123abcd"
    psql!("postgres", %(CREATE DATABASE "#{redundant}" TEMPLATE "#{@scratch}"))
    changed, kept = B.recover_interrupted!(target(@scratch), B::SPAWN, budget: 0)
    assert_empty changed
    assert_match(/#{redundant} .*not checked this time/, kept.sole)
    assert database_exists?(redundant)
    B.recover_interrupted!(target(@scratch), B::SPAWN)
    refute database_exists?(redundant), "the next run drops it"
  end

  # The clock is read for the deadline, before the copy, before the copy's
  # comparison and before the live database's: it passes the deadline
  # there, so no comparison starts after it.
  test "the clean-up of earlier copies stops at its deadline between one comparison and the next" do
    create_database_from_schema(@scratch)
    on_database(@scratch) { Walk.new(seed: 625).run }
    redundant = "#{@scratch}#{B::EARLIER_STAGING}0123abcd"
    psql!("postgres", %(CREATE DATABASE "#{redundant}" TEMPLATE "#{@scratch}"))
    reads = 0
    clock = -> { (reads += 1) >= 4 ? 1000.0 : 0.0 }
    changed, kept = B.recover_interrupted!(target(@scratch), B::SPAWN, clock: clock)
    assert_equal 4, reads
    assert_empty changed
    assert_match(/#{redundant} .*not checked this time/, kept.sole)
    assert database_exists?(redundant)
  end

  test "a comparison that runs past its time keeps the earlier copy, named" do
    create_database_from_schema(@scratch)
    on_database(@scratch) { Walk.new(seed: 626).run }
    redundant = "#{@scratch}#{B::EARLIER_STAGING}0123abcd"
    psql!("postgres", %(CREATE DATABASE "#{redundant}" TEMPLATE "#{@scratch}"))
    lock = PG.connect(host: config[:host], port: config[:port], user: config[:username],
      password: config[:password], dbname: @scratch)
    lock.exec("BEGIN")
    lock.exec("LOCK TABLE events IN ACCESS EXCLUSIVE MODE")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    changed, kept = B.recover_interrupted!(target(@scratch), B::SPAWN, digest_timeout: 0.2)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert_empty changed
    assert_match(/#{redundant} .*could not be checked or dropped: .*statement timeout/, kept.sole)
    assert database_exists?(redundant)
  ensure
    lock&.close
  end

  test "with no database under the live name, an earlier copy that holds events is kept" do
    create_database_from_schema(@scratch)
    on_database(@scratch) { Walk.new(seed: 627).run }
    copy = "#{@scratch}#{B::EARLIER_STAGING}0123abcd"
    psql!("postgres", %(CREATE DATABASE "#{copy}" TEMPLATE "#{@scratch}"))
    psql!("postgres", %(DROP DATABASE "#{@scratch}"))
    _out, err = capture_io { B.clear_leftover_copies(target(@scratch)) }
    assert_match(/#{copy} .*there is no database #{@scratch}/, err)
    assert database_exists?(copy)
  end

  test "a start clears only earlier builds' copies, and leaves this build's to bin/restore" do
    create_database_from_schema(@scratch)
    on_database(@scratch) { Walk.new(seed: 628).run }
    aside = "#{@scratch}#{B::SET_ASIDE}0123abcd"
    staged = "#{@scratch}#{B::STAGING}0123abcd"
    [ aside, staged ].each { |name| psql!("postgres", %(CREATE DATABASE "#{name}" TEMPLATE "#{@scratch}")) }
    # As a swap known to have committed leaves it; bin/restore keeps an
    # unmarked one.
    psql!("postgres", %(COMMENT ON DATABASE "#{aside}" IS '#{B::CONFIRMED_ASIDE}'))
    _out, err = capture_io { B.clear_leftover_copies(target(@scratch)) }
    assert_empty err
    assert_equal [ @scratch, aside, staged ].sort, restoring_databases.sort
    changed, _kept = B.recover_interrupted!(target(@scratch), B::SPAWN)
    assert_equal 2, changed.size
    assert_equal [ @scratch ], restoring_databases
  end

  test "an earlier copy of a database named leverage is kept, as its name is also the long-name prefix" do
    row = { "datname" => "leverage#{B::EARLIER_STAGING}0123abcd", "datallowconn" => "t" }
    reason = B.earlier_copy_kept_because(target("leverage"), row, live: true, time_left: -> { flunk "compared" })
    assert_match(/also the one an earlier build gave copies of databases with long names/, reason)
  end

  # Past 44 bytes every database's copies share the prefix leverage_restoring_,
  # so such a copy cannot be told apart from another database's, and is kept.
  test "an earlier staging copy under the shared long-name prefix is never dropped" do
    long = "#{@scratch}_#{'x' * (50 - @scratch.bytesize)}"
    shared = "leverage#{B::EARLIER_STAGING}#{SecureRandom.hex(4)}"
    create_database_from_schema(long)
    on_database(long) { Walk.new(seed: 623).run }
    psql!("postgres", %(CREATE DATABASE "#{shared}" TEMPLATE "#{long}"))
    _out, err = capture_io { B.prepare_public_upgrade!(folder: @folder, target: target(long)) }
    assert_match(/#{shared} .*too long to say which database/, err)
    assert database_exists?(shared)
  ensure
    Open3.capture2e(tool_env, "dropdb", *tool_args, "--maintenance-db=postgres", "--if-exists", "--force", shared) if shared
  end

  test "bin/restore with no file, or a file that is not there, exits non-zero" do
    _out, _err, status = bin_restore(@scratch)
    refute status.success?
    _out, err, status = bin_restore(@scratch, File.join(@folder, "leverage-missing.dump"))
    refute status.success?
    assert_match(/no dump/i, err)
    refute database_exists?(@scratch)
  end
end
