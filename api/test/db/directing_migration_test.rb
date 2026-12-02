require "test_helper"
require_relative "rows"
require_relative "../../db/migrate/20261201030000_add_directing_task_data"
require_relative "../../db/migrate/20261201030100_create_directing_solutions"
require_relative "../../db/migrate/20261201030200_create_directing_chat"
require_relative "../../db/migrate/20261201030300_create_directing_views"

class DirectingMigrationTest < ActiveSupport::TestCase
  include DbRows

  DIRECTING_MIGRATIONS = [ AddDirectingTaskData, CreateDirectingSolutions, CreateDirectingChat, CreateDirectingViews ].freeze

  # These fixtures start at the earlier schema. Other committing tests in a
  # Rails worker can already have recommendation jobs that never existed there.
  def before_setup
    @original = ActiveRecord::Base.connection_db_config
    name = "directing_migration_#{SecureRandom.hex(6)}"
    @scratch = @original.configuration_hash.merge(database: name)
    connection = ActiveRecord::Base.lease_connection
    connection.execute("CREATE DATABASE #{connection.quote_table_name(name)}")
    ActiveRecord::Tasks::DatabaseTasks.structure_load(@scratch, Rails.root.join("db/structure.sql").to_s)
    ActiveRecord::Base.establish_connection(@scratch)
    super
  end

  def after_teardown
    super
  ensure
    if @scratch
      ActiveRecord::Base.establish_connection(@original)
      connection = ActiveRecord::Base.lease_connection
      connection.execute("DROP DATABASE IF EXISTS #{connection.quote_table_name(@scratch.fetch(:database))}")
    end
  end

  test "the four Directing agents migrations roll down and back up on an empty workspace" do
    round_trip

    assert_equal [ [ 0 ] ], sql("SELECT count(*) FROM mentions WHERE workspace_id = $1", workspace).rows
  end

  test "the four Directing agents migrations restore their shape while preserving earlier content" do
    at = Time.utc(2026, 11, 15)
    task_id = legacy_task("backlog", at, initial: "backlog")
    author = seat
    hold_id = legacy_hold(task_id, author, at, detail: "A made-up access request")
    kept = insert("comments", workspace_id: workspace, task_id: task_id, author_kind: "owner",
      text: "A kept comment", created_at: at)
    tombstone = insert("comments", workspace_id: workspace, task_id: task_id, author_kind: "owner",
      text: nil, created_at: at, content_deleted_at: at + 1.minute)
    insert("mentions", workspace_id: workspace, author_kind: "owner", owner_comment_id: tombstone,
      source_comment_id: tombstone, task_id: task_id, seat_id: author, opened_at: at)
    insert("views", workspace_id: workspace, name: "A made-up view", position: 1, layout: "list", sorting: "priority")

    round_trip

    assert_equal [ [ kept, "A kept comment", nil ] ],
      sql("SELECT id, text, content_deleted_at FROM comments WHERE task_id = $1", task_id).rows
    assert_equal [ [ at, nil, at ] ], task_fields(task_id)
    assert_equal [ [ hold_id, task_id, author, hold_id, at, nil, "A made-up access request", nil ] ], request_fields(hold_id)
    assert_equal [ [ 0 ] ], sql("SELECT count(*) FROM views WHERE workspace_id = $1", workspace).rows
  end

  test "FR-153: the upgrade dates each existing task from its real state change" do
    # Recreate the earlier tables inside the test transaction.
    db.execute <<~SQL
      DROP TABLE tag_release_exclusions, task_tags;
      DROP TRIGGER tasks_date_state_change ON tasks;
      DROP FUNCTION leverage_date_task_state_change();
      ALTER TABLE tasks DROP COLUMN state_changed_at, DROP COLUMN delegate_seat_id;
    SQL

    started = Time.utc(2026, 11, 15)
    changed = started + 1.hour
    later = changed + 1.hour
    ready = legacy_task("ready", started, initial: "backlog")
    historical_event(ready, "task.ready", started + 10.minutes)
    historical_event(ready, "task.claimed", started + 20.minutes)
    historical_event(ready, "task.lease_expired", changed, effective_at: changed - 5.minutes)
    historical_event(ready, "task.changed", later)

    finishing = legacy_task("finishing", started, initial: "backlog")
    historical_event(finishing, "task.submitted", started + 30.minutes)
    historical_event(finishing, "action.requested", changed)
    historical_event(finishing, "action.requested", changed)
    historical_event(finishing, "task.released", later)

    rework = legacy_task("working", started, initial: "backlog")
    historical_event(rework, "task.submitted", started + 30.minutes)
    historical_event(rework, "review.failed", changed, payload: { lease_seat_id: seat })

    ideas = legacy_task("ideas", started, initial: "imaginarium")

    sql("SET CONSTRAINTS ALL IMMEDIATE")
    sql("SET CONSTRAINTS ALL DEFERRED")
    migrate(AddDirectingTaskData)

    assert_equal [ [ changed, nil, started ] ], task_fields(ready)
    assert_equal [ [ changed, nil, started ] ], task_fields(finishing)
    assert_equal [ [ changed, nil, started ] ], task_fields(rework)
    assert_equal [ [ started, nil, started ] ], task_fields(ideas)
  end

  test "FR-137 and FR-138: earlier access holds and inbox items keep their identities and contents" do
    db.execute <<~SQL
      DROP TABLE access_responses, access_requests, inbox_notes;
      DROP INDEX index_inbox_items_open_by_subject;
      ALTER TABLE inbox_items DROP COLUMN revision, DROP COLUMN recommended_choice,
        DROP COLUMN recommendation_reason, DROP COLUMN suggested_value, DROP COLUMN content_deleted_at;
      ALTER TABLE questions DROP COLUMN solutions;
      ALTER TABLE jobs DROP COLUMN item_revision;
    SQL

    task_id = task
    asked_at = Time.utc(2026, 11, 15)
    active_seat = seat
    removed_seat = seat(removed_at: asked_at + 1.hour)
    detail = "A made-up access request"
    open_hold = legacy_hold(task_id, active_seat, asked_at, detail: detail)
    closed_hold = legacy_hold(task_id, removed_seat, asked_at, closed_at: asked_at + 10.minutes)
    unrelated = legacy_hold(task_id, active_seat, asked_at, reason: "owner")
    inbox_id = insert("inbox_items", workspace_id: workspace, kind: "access_request", about_kind: "task", about_id: task_id,
      hold_id: open_hold, choices: [ "mark_access_granted" ], facts: {}, opened_at: asked_at)
    question_id = insert("questions", workspace_id: workspace, task_id: task_id, asking_seat_id: active_seat,
      text: "Can I use the sandbox?", blocking: true, asked_at: asked_at)

    migrate(CreateDirectingSolutions)

    assert_equal [ [ open_hold, task_id, active_seat, open_hold, asked_at, nil, detail, nil ] ], request_fields(open_hold)
    assert_equal [ [ closed_hold, task_id, removed_seat, closed_hold, asked_at, nil, nil, asked_at + 10.minutes ] ],
      request_fields(closed_hold)
    assert_empty request_fields(unrelated)
    assert_equal [ [ open_hold, '["mark_access_granted"]', "open", 1, nil ] ],
      sql("SELECT hold_id, choices::text, state, revision, recommended_choice FROM inbox_items WHERE id = $1", inbox_id).rows
    assert_equal [ [ "Can I use the sandbox?", nil ] ],
      sql("SELECT text, solutions FROM questions WHERE id = $1", question_id).rows
  end

  private

  def migrate(migration_class, direction = :up)
    migration_class.new.tap { |migration| migration.verbose = false }.migrate(direction)
  end

  def round_trip
    sql("SET CONSTRAINTS ALL IMMEDIATE")
    DIRECTING_MIGRATIONS.reverse_each { |migration| migrate(migration, :down) }
    %i[views mentions access_requests task_tags].each { |table| refute db.table_exists?(table), "rollback left #{table}" }
    refute db.column_exists?(:tasks, :delegate_seat_id)
    refute db.column_exists?(:jobs, :item_revision)
    refute db.column_exists?(:comments, :content_deleted_at)
    error = assert_rejected(ActiveRecord::NotNullViolation) do
      sql(<<~SQL, workspace, SecureRandom.uuid)
        INSERT INTO comments(workspace_id, task_id, author_kind, text, created_at)
        VALUES ($1, $2, 'owner', NULL, clock_timestamp())
      SQL
    end
    assert_match(/column "text"/, error.message)
    DIRECTING_MIGRATIONS.each { |migration| migrate(migration) }
    %i[views mentions access_requests task_tags].each { |table| assert db.table_exists?(table), "upgrade missed #{table}" }
    assert db.column_exists?(:tasks, :delegate_seat_id)
    assert db.column_exists?(:jobs, :item_revision)
    assert db.column_exists?(:comments, :content_deleted_at)
    sql("SET CONSTRAINTS ALL DEFERRED")
  end

  def legacy_task(state, at, initial:)
    id = insert("tasks", workspace_id: workspace, state: state, created_at: at, updated_at: at)
    historical_event(id, "task.created", at, payload: { state: initial })
    id
  end

  def historical_event(task_id, type, at, **values)
    event(task_id: task_id, type: type, at: at, effective_at: at, **values)
  end

  def task_fields(id)
    sql("SELECT state_changed_at, delegate_seat_id, updated_at FROM tasks WHERE id = $1", id).rows
  end

  def legacy_hold(task_id, seat_id, asked_at, **values)
    insert("holds", **{
      workspace_id: workspace, task_id: task_id, reason: "access", opened_at: asked_at,
      opened_by_kind: "seat", opened_by_id: seat_id
    }.merge(values))
  end

  def request_fields(id)
    sql(<<~SQL, id).rows
      SELECT request.id, request.task_id, request.asking_seat_id, request.hold_id, request.opened_at,
             request.solutions, hold.detail, hold.closed_at
      FROM access_requests AS request JOIN holds AS hold ON hold.id = request.hold_id
      WHERE request.id = $1
    SQL
  end
end
