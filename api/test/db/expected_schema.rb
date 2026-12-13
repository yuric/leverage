# The tables the migrations must build, as data: every table, column, index,
# unique constraint and foreign key. schema_test.rb compares the database
# with it. The PRD's Data model is the requirement (docs/PRD.md, "Data
# model"); the choices for what it leaves open are in the milestone plan
# (DB-1 to DB-47) and in api/contract/README.md.
#
# Types are spelled as PostgreSQL's format_type prints them; defaults as
# pg_get_expr prints them. Index WHERE clauses are compared as
# pg_get_indexdef prints them.
module ExpectedSchema
  TZ = "timestamp with time zone".freeze
  MONEY = "numeric(14,6)".freeze
  NOW = "CURRENT_TIMESTAMP".freeze

  # Column: [type, nullable, default].
  def self.col(type, null: false, default: nil)
    [ type, null, default ].freeze
  end

  def self.uuid(null: false) = col("uuid", null: null)
  def self.text(null: false, default: nil) = col("text", null: null, default: default)
  def self.int(null: false, default: nil) = col("integer", null: null, default: default)
  def self.bigint(null: false) = col("bigint", null: null)
  def self.bool(default) = col("boolean", default: default)
  def self.time(null: true) = col(TZ, null: null)
  def self.jsonb(null: false, default: nil) = col("jsonb", null: null, default: default)
  def self.money(null: true, default: nil) = col(MONEY, null: null, default: default)

  ID = { "id" => col("uuid", default: "gen_random_uuid()") }.freeze
  OWNED = ID.merge("workspace_id" => uuid).freeze
  CREATED = { "created_at" => col(TZ, default: NOW) }.freeze
  STAMPS = CREATED.merge("updated_at" => col(TZ, default: NOW)).freeze

  # Index: [columns, unique, where, nulls_not_distinct]. Primary keys are not
  # listed; the indexes behind unique constraints are.
  def self.idx(*columns, unique: false, where: nil, nulls_not_distinct: false)
    [ columns.freeze, unique, where, nulls_not_distinct ].freeze
  end

  # Foreign key: [column, referenced table, on delete].
  def self.fk(column, table, on_delete: :restrict)
    [ column, table, on_delete ].freeze
  end

  TABLES = {
    "workspaces" => {
      columns: ID.merge(
        "lease_length_seconds" => int(default: "3600"),
        "check_queue_timeout_seconds" => int(default: "120"),
        "check_run_timeout_seconds" => int(default: "300"),
        "maximum_rounds" => int(default: "3"),
        "rerun_limit" => int(default: "3"),
        "recovery_time_ceiling_seconds" => int(null: true),
        "last_seq" => col("bigint", default: "0"),
        # DB-53: the workspace's Imaginarium project, known by its id.
        "imaginarium_project_id" => uuid(null: true),
        "default_views_seeded_at" => time,
        # FR-208: the plan's agents count the owner's app sent,
        # null for unlimited, and when it was sent.
        "plan_agents_count" => int(null: true),
        "plan_agents_count_sent_at" => time
      ).merge(STAMPS),
      indexes: [],
      foreign_keys: [ fk("imaginarium_project_id", "projects") ]
    },
    "users" => {
      columns: OWNED.merge(
        "email_address" => text,
        "hosted_account_id" => uuid(null: true),
        "password_digest" => text
      ).merge(STAMPS),
      indexes: [ idx("workspace_id", unique: true), idx("email_address", unique: true), idx("hosted_account_id", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces") ]
    },
    "sessions" => {
      columns: OWNED.merge(
        "user_id" => uuid,
        "token_hash" => text,
        "expires_at" => time,
        "lease_boot_id" => uuid(null: true),
        "lease_remaining_us" => bigint(null: true),
        "lease_wall_at" => time,
        "lease_elapsed_us" => bigint(null: true),
        "lease_expired_at" => time,
        "last_used_at" => time
      ).merge(STAMPS),
      indexes: [ idx("workspace_id"), idx("user_id"), idx("token_hash", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("user_id", "users", on_delete: :cascade) ]
    },
    # FR-214 (ADR 0044 decision 9, proposed): the board read's count.
    "board_read_counts" => {
      columns: OWNED.merge("seat_id" => uuid, "read_at" => time(null: false)),
      indexes: [ idx("seat_id", "read_at") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("seat_id", "seats") ]
    },
    "hosted_adoption_attempts" => {
      columns: OWNED.merge(
        "hosted_account_id" => uuid(null: true),
        "overflow" => bool("false"),
        "failures" => int,
        "last_failed_at" => time(null: false)
      ),
      indexes: [ idx("workspace_id", "hosted_account_id", unique: true),
                 idx("workspace_id", unique: true, where: "(hosted_account_id IS NULL)") ],
      foreign_keys: [ fk("workspace_id", "workspaces") ]
    },
    "credentials" => {
      columns: OWNED.merge(
        "kind" => text,
        "provider" => text,
        "name" => text,
        "masked_label" => text(null: true),
        "plan" => text(null: true),
        "account_email" => text(null: true),
        "state" => text(default: "'active'::text"),
        "limited_until" => time,
        # Milestone 3 plan HE-3: a limit was reported; limited_until says
        # when it ends, if the provider said.
        "limited_since" => time,
        "position" => int,
        "model" => text(null: true),
        "effort" => text(null: true),
        "strength_rank" => int(null: true),
        "last_verified_at" => time,
        # FR-064: the provider descriptor's single_login, set by Add
        # credential; no default, so every insert states it.
        "single_login" => col("boolean"),
        # FR-077, ADR 0024 item 17: a token's per-run spend ceiling; null
        # for a login (a check constraint).
        "run_spend_ceiling" => money
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id", "kind", "provider", "name", unique: true),
        idx("workspace_id", "position", unique: true),
        idx("workspace_id", "provider", unique: true, where: "(single_login AND (kind = 'login'::text))")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces") ],
      deferrable_uniques: [ %w[workspace_id position] ]
    },
    "credential_readings" => {
      columns: OWNED.merge(
        "credential_id" => uuid,
        "observed_at" => time(null: false),
        "state" => text,
        "figures" => jsonb(default: "'[]'::jsonb"),
        "resets" => jsonb(null: true),
        "tool_version" => text(null: true)
      ).merge(CREATED),
      indexes: [ idx("workspace_id"), idx("credential_id", "observed_at") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("credential_id", "credentials", on_delete: :cascade) ]
    },
    "helpers" => {
      columns: OWNED.merge(
        "name" => text,
        "token_hash" => text,
        "last_reported_at" => time
      ).merge(STAMPS),
      indexes: [ idx("workspace_id", unique: true), idx("token_hash", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces") ]
    },
    "seats" => {
      columns: OWNED.merge(
        "name" => text,
        "provider" => text,
        "model" => text,
        "effort" => text,
        "role" => text,
        "strength_rank" => int,
        "credential_id" => uuid(null: true),
        "enabled" => bool("true"),
        "paused" => bool("false"),
        "token_hash" => text(null: true),
        "last_polled_at" => time,
        "run_state" => text(null: true),
        "removed_at" => time,
        "wanted_running" => bool("false"),
        # Milestone 3 plan HD-3: the credential the seat's current token was
        # issued for (no foreign key, as DB-10), and why its last run ended.
        "run_credential_id" => uuid(null: true),
        "run_stop_reason" => text(null: true),
        "run_restart_attempts" => int(default: "0"),
        "run_restart_due_at" => time,
        "run_restart_request_id" => uuid(null: true),
        "run_started_at" => time,
        # App round 2 (UX-10): the seat's permissions, all on by default.
        "may_work" => bool("true"),
        "may_deliver" => bool("true"),
        "may_create" => bool("true"),
        # FR-213 (ADR 0044, proposed): Read the board, off by default, and
        # the projects it may read.
        "may_read_board" => bool("false"),
        "board_project_ids" => col("uuid[]", default: "'{}'::uuid[]"),
        # FR-211 (proposed): Add outward actions, off for every seat.
        "may_add_actions" => bool("false"),
        # FR-207 to FR-209 (ADR 0042): Manage agents (null for the default
        # limits, false for off, or custom limits) and the seat that added
        # this one.
        "manage_agents" => jsonb(null: true),
        "added_by_seat_id" => uuid(null: true)
      ).merge(STAMPS),
      indexes: [ idx("workspace_id"), idx("credential_id"), idx("token_hash", unique: true), idx("added_by_seat_id") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("credential_id", "credentials"), fk("added_by_seat_id", "seats") ]
    },
    "helper_requests" => {
      columns: OWNED.merge(
        "kind" => text,
        "seat_id" => uuid(null: true),
        "credential_id" => uuid(null: true),
        "state" => text(default: "'queued'::text"),
        "requested_at" => time(null: false),
        "picked_up_at" => time,
        "finished_at" => time,
        "result" => jsonb(null: true),
        "params" => jsonb(default: "'{}'::jsonb"),
        "progress" => jsonb(default: "'[]'::jsonb")
      ).merge(STAMPS),
      indexes: [ idx("workspace_id"), idx("seat_id") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("seat_id", "seats") ]
    },
    "projects" => {
      columns: OWNED.merge(
        "name" => text(null: true),
        "goal" => text(null: true),
        "budget" => money,
        "spent" => money(null: false, default: "0.0"),
        "paused" => bool("false"),
        "brief_version" => int(default: "0"),
        "build_commands" => col("text[]", default: "'{}'::text[]"),
        "content_deleted_at" => time
      ).merge(STAMPS),
      indexes: [ idx("workspace_id") ],
      foreign_keys: [ fk("workspace_id", "workspaces") ]
    },
    "brief_entries" => {
      columns: OWNED.merge(
        "project_id" => uuid,
        "position" => int,
        "kind" => text,
        "text" => text(null: true),
        "author_kind" => text,
        "author_id" => uuid(null: true)
      ).merge(STAMPS),
      indexes: [ idx("workspace_id"), idx("project_id"), idx("project_id", "position", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("project_id", "projects") ]
    },
    "rules" => {
      columns: OWNED.merge(
        "key" => text,
        "enabled" => col("boolean"),
        "current_version" => int,
        "removed_at" => time
      ).merge(STAMPS),
      indexes: [ idx("workspace_id", "key", unique: true) ],
      # The current version is a version of this rule (deferred).
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("id, current_version", "rule_versions") ]
    },
    "rule_versions" => {
      # No `enabled`: it lives on rules (PRD, Data model; P-4).
      columns: OWNED.merge(
        "rule_id" => uuid,
        "version" => int,
        "key" => text,
        "name" => text,
        "hook" => text,
        "scope_kind" => text,
        "scope_values" => jsonb(default: "'[]'::jsonb"),
        "kind" => text,
        "checker" => text,
        "checker_function" => text(null: true),
        "parameters" => jsonb(null: true),
        "instruction" => text(null: true),
        "checker_role" => text(null: true),
        "on_fail" => text(null: true),
        "route" => text(null: true),
        "queue_timeout_seconds" => int(null: true),
        "run_timeout_seconds" => int(null: true),
        "origin" => text,
        "author_kind" => text,
        "author_id" => uuid(null: true)
      ).merge(CREATED),
      indexes: [ idx("workspace_id"), idx("rule_id", "version", unique: true), idx("rule_id", "id", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("rule_id", "rules") ]
    },
    "imaginarium_catalogs" => {
      columns: { "version" => int, "document" => jsonb },
      indexes: [],
      foreign_keys: [],
      primary_key: "version"
    },
    "tasks" => {
      columns: OWNED.merge(
        "project_id" => uuid(null: true),
        "title" => text(null: true),
        "details" => text(null: true),
        "work_reference" => text(null: true),
        "state" => text,
        "round" => int(default: "0"),
        "holder_seat_id" => uuid(null: true),
        "builder_seat_id" => uuid(null: true),
        "delegate_seat_id" => uuid(null: true),
        "state_changed_at" => col(TZ, default: "clock_timestamp()"),
        "lease_due_at" => time,
        "lease_time_left_while_paused" => col("interval", null: true),
        "minimum_strength_rank" => int(null: true),
        "contract_version" => int(default: "0"),
        "imaginarium_entry_id" => col("character varying(128)", null: true),
        "imaginarium_catalog_version" => int(null: true),
        "budget_cap" => money,
        "spent" => money(null: false, default: "0.0"),
        "priority" => text(default: "'normal'::text"),
        "extra_rounds" => int(default: "0"),
        "credential_id" => uuid(null: true),
        "resume_pending_since" => time,
        "content_deleted_at" => time,
        # FR-211 (proposed): the task an agent's task was added from.
        "added_from_task_id" => uuid(null: true)
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("project_id"),
        idx("holder_seat_id", unique: true, where: "(holder_seat_id IS NOT NULL)"),
        idx("builder_seat_id"),
        idx("delegate_seat_id"),
        idx("workspace_id", "state", "state_changed_at"),
        idx("workspace_id", "( CASE priority WHEN 'high'::text THEN 0 WHEN 'normal'::text THEN 1 ELSE 2 END)", "created_at", "id",
          where: "((state = 'ready'::text) AND (holder_seat_id IS NULL))"),
        idx("workspace_id", where: "((state = 'finishing'::text) AND (holder_seat_id IS NULL))")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("project_id", "projects"),
        fk("holder_seat_id", "seats"), fk("builder_seat_id", "seats"), fk("delegate_seat_id", "seats")
      ]
    },
    "criteria" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "position" => int,
        "text" => text(null: true),
        "kind" => text,
        "state" => text(default: "'open'::text"),
        "passed_at" => time,
        "passed_by_seat_id" => uuid(null: true),
        "removed_at" => time
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("task_id"),
        idx("task_id", "position", unique: true, where: "(removed_at IS NULL)"),
        idx("passed_by_seat_id")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("passed_by_seat_id", "seats") ]
    },
    "evidence" => {
      columns: OWNED.merge(
        "criterion_id" => uuid,
        "kind" => text,
        "value" => text(null: true),
        "attached_by_seat_id" => uuid
      ).merge(STAMPS),
      indexes: [ idx("workspace_id"), idx("criterion_id"), idx("attached_by_seat_id") ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("criterion_id", "criteria"), fk("attached_by_seat_id", "seats")
      ]
    },
    "reviews" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "round" => int,
        "reviewer_seat_id" => uuid(null: true),
        "lease_due_at" => time,
        "lease_time_left_while_paused" => col("interval", null: true),
        "verdict" => text(null: true),
        "failed_criteria" => col("uuid[]", null: true),
        "failed_rule_check_id" => uuid(null: true),
        "notes" => text(null: true),
        "handoff_note" => text(null: true),
        "credential_id" => uuid(null: true)
      ).merge(STAMPS).merge(
        # FR-173: the work snapshot of a round of a task with Deploy a live app.
        "snapshot_hash" => text(null: true),
        "snapshot_path" => text(null: true)
      ),
      indexes: [
        idx("workspace_id"),
        idx("task_id", "round", unique: true),
        idx("reviewer_seat_id", unique: true, where: "((reviewer_seat_id IS NOT NULL) AND (verdict IS NULL))"),
        idx("failed_rule_check_id")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("task_id", "tasks"),
        fk("reviewer_seat_id", "seats"), fk("failed_rule_check_id", "rule_checks")
      ]
    },
    "questions" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "asking_seat_id" => uuid,
        "text" => text(null: true),
        "assumption" => text(null: true),
        "solutions" => jsonb(null: true),
        "blocking" => col("boolean"),
        "outcome" => text(default: "'open'::text"),
        "answer" => text(null: true),
        "basis" => text(null: true),
        "answered_by_kind" => text(null: true),
        "answered_by_id" => uuid(null: true),
        "asked_at" => time(null: false),
        "answered_at" => time,
        "read_at" => time
      ).merge(STAMPS),
      indexes: [ idx("workspace_id"), idx("task_id"), idx("asking_seat_id") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("asking_seat_id", "seats") ]
    },
    "comments" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "author_seat_id" => uuid(null: true),
        "author_kind" => text,
        "text" => text(null: true),
        "created_at" => time(null: false),
        "content_deleted_at" => time
      ),
      indexes: [ idx("workspace_id"), idx("task_id", "created_at", "id") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("author_seat_id", "seats") ]
    },
    # FR-199: one run of a seat on a task. credential_id has no foreign key:
    # a removed credential keeps its runs.
    "task_runs" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "seat_id" => uuid,
        "credential_id" => uuid(null: true),
        "provider" => text(null: true),
        "model" => text(null: true),
        "position" => int,
        "run_key" => text,
        "started_at" => time(null: false),
        "interruption" => text(null: true),
        "interruption_event_id" => uuid(null: true),
        "ended_at" => time,
        "provider_thread_id" => text(null: true),
        "transcript_state" => text,
        "unavailable_reason" => text(null: true)
      ).merge(STAMPS),
      indexes: [ idx("workspace_id", "task_id"), idx("task_id", "position", unique: true),
                 idx("task_id", "seat_id", "run_key", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("seat_id", "seats") ]
    },
    # FR-200: a run's transcript.
    "task_run_entries" => {
      columns: OWNED.merge(
        "task_run_id" => uuid,
        "position" => int,
        "kind" => text,
        "text" => text,
        "truncated" => col("boolean"),
        "recorded_at" => time(null: false)
      ).merge(CREATED),
      indexes: [ idx("workspace_id"), idx("task_run_id", "position", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_run_id", "task_runs", on_delete: :cascade) ]
    },
    "actions" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "position" => int,
        "kind" => text,
        "description" => text(null: true),
        "state" => text(default: "'contracted'::text"),
        "approved_by_kind" => text(null: true),
        "approved_by_id" => uuid(null: true),
        "approval_job_id" => uuid(null: true)
      ).merge(STAMPS).merge(
        # FR-176 to FR-178: a deploy's approved digest, its last push grant
        # and, from its receipt, the app's address.
        "image_digest" => text(null: true),
        "grant_id" => text(null: true),
        "app_address" => text(null: true),
        # FR-211, FR-212 (proposed): the seat that added the action, its
        # advisory condition and the builder's evidence of its latest start.
        "added_by_seat_id" => uuid(null: true),
        "condition" => text(null: true),
        "start_evidence" => jsonb(null: true)
      ),
      indexes: [ idx("workspace_id"), idx("task_id", "position", unique: true), idx("approval_job_id") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("approval_job_id", "jobs") ]
    },
    "events" => {
      columns: ID.merge(
        "workspace_id" => uuid,
        "seq" => col("bigint"),
        "at" => time(null: false),
        "effective_at" => time(null: false),
        "type" => text,
        "schema_version" => int,
        "actor_kind" => text,
        "actor_id" => uuid(null: true),
        "project_id" => uuid(null: true),
        "task_id" => uuid(null: true),
        "round" => int(null: true),
        "subject_kind" => text(null: true),
        "subject_id" => uuid(null: true),
        "cause_id" => uuid(null: true),
        "command_id" => text(null: true),
        "payload" => jsonb
      ).merge(CREATED).merge("xact_id" => col("xid8", default: "pg_current_xact_id()")),
      indexes: [
        idx("workspace_id", "seq", unique: true),
        idx("workspace_id", "task_id", "seq"),
        idx("workspace_id", "type", "subject_id"),
        idx("task_id", "xact_id"),
        idx("command_id"),
        idx("task_id"),
        idx("project_id"),
        idx("cause_id"),
        # FR-168: Analytics counts events by type over a period.
        idx("workspace_id", "type", "effective_at")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("project_id", "projects"),
        fk("task_id", "tasks"), fk("cause_id", "events")
      ]
    },
    "pending_transitions" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "command_key" => text,
        "command" => text,
        "requester_kind" => text,
        "requester_id" => uuid,
        "frozen_rule_version_ids" => col("uuid[]", default: "'{}'::uuid[]"),
        "state" => text(default: "'pending'::text"),
        "reasons" => jsonb(null: true),
        # The request the transition completes with, kept only while it is
        # pending (milestone 4 plan RE-2; PRD, Data model).
        "params" => jsonb(null: true)
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("task_id"),
        idx("task_id", unique: true, where: "(state = 'pending'::text)")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks") ]
    },
    "jobs" => {
      columns: OWNED.merge(
        "kind" => text,
        "task_id" => uuid(null: true),
        "project_id" => uuid(null: true),
        "target_kind" => text,
        "target_id" => uuid,
        "seat_role" => text,
        "claimed_by_seat_id" => uuid(null: true),
        "state" => text(default: "'queued'::text"),
        "queued_at" => time(null: false),
        "claimed_at" => time,
        "finished_at" => time,
        "input" => jsonb(null: true),
        "result" => jsonb(null: true),
        "tokens" => col("bigint", null: true),
        "spend" => money,
        "credential_id" => uuid(null: true),
        # Which try of its check or draft the job is: a draft's second miss
        # must know it is the second (DB-31, milestone 4 plan §2.3).
        "attempt_number" => int(default: "1"),
        "item_revision" => int(null: true)
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"), idx("task_id"), idx("project_id"), idx("claimed_by_seat_id"),
        idx("workspace_id", "target_id", "item_revision", unique: true,
            where: "((kind = 'propose_solutions'::text) AND (state = ANY (ARRAY['queued'::text, 'claimed'::text])))")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("task_id", "tasks"),
        fk("project_id", "projects"), fk("claimed_by_seat_id", "seats")
      ]
    },
    "rule_checks" => {
      columns: OWNED.merge(
        "task_id" => uuid(null: true),
        "project_id" => uuid(null: true),
        "rule_id" => uuid,
        "rule_version_id" => uuid,
        "hook" => text,
        "round" => int(null: true),
        "subject_kind" => text(null: true),
        "subject_id" => uuid(null: true),
        "input_hash" => text,
        "result" => text(null: true),
        "effect" => text(null: true),
        "reason" => text(null: true),
        "pending_transition_id" => uuid(null: true),
        "overridden_by_user_id" => uuid(null: true),
        "overridden_at" => time,
        "override_reason" => text(null: true)
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("task_id", "rule_version_id", "hook", "round", "subject_kind", "subject_id", "input_hash",
            unique: true, nulls_not_distinct: true),
        idx("project_id"),
        idx("rule_id"),
        idx("rule_version_id"),
        idx("pending_transition_id"),
        idx("overridden_by_user_id")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("project_id", "projects"),
        fk("rule_id", "rules"), fk("rule_version_id", "rule_versions"), fk("rule_id, rule_version_id", "rule_versions"),
        fk("pending_transition_id", "pending_transitions"), fk("overridden_by_user_id", "users")
      ]
    },
    "rule_check_attempts" => {
      columns: OWNED.merge(
        "rule_check_id" => uuid,
        "attempt_number" => int,
        "job_id" => uuid(null: true),
        "checker_seat_id" => uuid(null: true),
        "queued_at" => time(null: false),
        "started_at" => time,
        "finished_at" => time,
        "tokens" => col("bigint", null: true),
        "spend" => money
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("rule_check_id", "attempt_number", unique: true),
        idx("job_id"),
        idx("checker_seat_id")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("rule_check_id", "rule_checks"),
        fk("job_id", "jobs"), fk("checker_seat_id", "seats")
      ]
    },
    "holds" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "project_id" => uuid(null: true),
        "reason" => text,
        "rule_id" => uuid(null: true),
        "rule_check_id" => uuid(null: true),
        "action_id" => uuid(null: true),
        "credential_id" => uuid(null: true),
        "detail" => text(null: true),
        "opened_at" => time(null: false),
        "closed_at" => time,
        "opened_by_kind" => text,
        "opened_by_id" => uuid(null: true),
        "closed_by_kind" => text(null: true),
        "closed_by_id" => uuid(null: true)
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("task_id"),
        idx("task_id", where: "(closed_at IS NULL)"),
        idx("project_id"),
        idx("rule_id"),
        idx("rule_check_id"),
        idx("action_id"),
        # The re-review of Hosted apps, N6: one open hosted apps hold of a reason per task.
        idx("task_id", "reason", unique: true,
          where: "((closed_at IS NULL) AND (reason = ANY (ARRAY['snapshot_failed'::text, 'build_unavailable'::text, 'deploy_failed'::text])))")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("project_id", "projects"),
        fk("rule_id", "rules"), fk("rule_check_id", "rule_checks"), fk("action_id", "actions")
      ]
    },
    "inbox_items" => {
      columns: OWNED.merge(
        "kind" => text,
        "about_kind" => text,
        "about_id" => uuid(null: true),
        "hold_id" => uuid(null: true),
        "credential_id" => uuid(null: true),
        "choices" => jsonb,
        "facts" => jsonb,
        "revision" => int(default: "1"),
        "recommended_choice" => text(null: true),
        "recommendation_reason" => text(null: true),
        "suggested_value" => jsonb(null: true),
        "content_deleted_at" => time,
        "state" => text(default: "'open'::text"),
        "opened_at" => time(null: false),
        "resolved_by_kind" => text(null: true),
        "resolved_by_id" => uuid(null: true),
        "resolved_at" => time
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("hold_id"),
        idx("workspace_id", unique: true,
            where: "((kind = 'orchestrator_offline'::text) AND (state = 'open'::text))"),
        idx("about_id", unique: true,
            where: "((kind = 'no_reviewer_eligible'::text) AND (state = 'open'::text))"),
        idx("about_id", unique: true,
            where: "((kind = 'agent_restart_failed'::text) AND (state = 'open'::text))"),
        idx("hold_id", unique: true, where: "(state = 'open'::text)"),
        idx("workspace_id", "about_kind", "about_id", "opened_at", where: "(state = 'open'::text)"),
        # FR-168: Analytics counts the items opened in a period.
        idx("workspace_id", "opened_at")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("hold_id", "holds") ]
    },
    "access_requests" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "asking_seat_id" => uuid,
        "hold_id" => uuid,
        "solutions" => jsonb(null: true),
        "opened_at" => time(null: false)
      ),
      indexes: [ idx("workspace_id"), idx("task_id"), idx("asking_seat_id"), idx("hold_id", unique: true) ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("asking_seat_id", "seats"), fk("hold_id", "holds")
      ]
    },
    "access_responses" => {
      columns: OWNED.merge(
        "access_request_id" => uuid,
        "text" => text(null: true),
        "settles" => col("boolean"),
        "created_at" => time(null: false),
        "read_at" => time
      ),
      indexes: [
        idx("workspace_id"), idx("access_request_id"),
        idx("access_request_id", "created_at", "id", where: "(read_at IS NULL)")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("access_request_id", "access_requests") ]
    },
    "inbox_notes" => {
      columns: OWNED.merge("inbox_item_id" => uuid, "text" => text(null: true), "created_at" => time(null: false)),
      indexes: [ idx("workspace_id"), idx("inbox_item_id", "created_at", "id") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("inbox_item_id", "inbox_items") ]
    },
    "chat_messages" => {
      columns: OWNED.merge(
        "author_kind" => text,
        "author_seat_id" => uuid(null: true),
        "text" => text(null: true),
        "task_id" => uuid(null: true),
        "reply_to_mention_id" => uuid(null: true),
        "task_requested" => bool("false"),
        "requested_project_id" => uuid(null: true),
        "requested_task_id" => uuid(null: true),
        "request_lapsed_at" => time,
        "created_at" => time(null: false),
        "deleted_at" => time
      ),
      indexes: [
        idx("workspace_id", "created_at", "id"), idx("task_id"),
        idx("reply_to_mention_id", unique: true), idx("requested_task_id", unique: true)
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("author_seat_id", "seats"), fk("task_id", "tasks"),
        fk("reply_to_mention_id", "mentions"), fk("requested_project_id", "projects"), fk("requested_task_id", "tasks")
      ]
    },
    "mentions" => {
      columns: OWNED.merge(
        "author_kind" => text,
        "author_seat_id" => uuid(null: true),
        "owner_chat_message_id" => uuid(null: true),
        "owner_comment_id" => uuid(null: true),
        "routed_as_orchestrator" => bool("false"),
        "source_chat_message_id" => uuid(null: true),
        "source_comment_id" => uuid(null: true),
        "seat_id" => uuid(null: true),
        "task_id" => uuid(null: true),
        "billing_project_id" => uuid(null: true),
        "state" => text(default: "'waiting'::text"),
        "rearm_required" => bool("false"),
        "reply_chat_message_id" => uuid(null: true),
        "reply_comment_id" => uuid(null: true),
        "reply_outcomes" => jsonb(default: "'[]'::jsonb"),
        "opened_at" => time(null: false),
        "closed_at" => time
      ),
      indexes: [
        idx("owner_chat_message_id"), idx("owner_comment_id"), idx("source_chat_message_id"), idx("source_comment_id"),
        idx("task_id"), idx("billing_project_id"), idx("reply_chat_message_id", unique: true), idx("reply_comment_id", unique: true),
        idx("workspace_id", "seat_id", "opened_at", where: "((state = 'waiting'::text) AND (NOT rearm_required))"),
        idx("workspace_id", "opened_at", where: "(author_kind = 'seat'::text)"),
        idx("workspace_id", "author_seat_id", "opened_at", where: "((seat_id IS NULL) AND (closed_at IS NULL))")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("author_seat_id", "seats"), fk("owner_chat_message_id", "chat_messages"),
        fk("owner_comment_id", "comments"), fk("source_chat_message_id", "chat_messages"), fk("source_comment_id", "comments"),
        fk("seat_id", "seats"), fk("task_id", "tasks"), fk("billing_project_id", "projects"),
        fk("reply_chat_message_id", "chat_messages"), fk("reply_comment_id", "comments")
      ]
    },
    "mention_attempts" => {
      columns: OWNED.merge(
        "mention_id" => uuid,
        "credential_id" => uuid(null: true),
        "opened_at" => time(null: false),
        "ends_at" => time(null: false),
        "ended_at" => time,
        "ending" => text(null: true),
        "tokens" => bigint(null: true),
        "spend" => money,
        "reported_at" => time,
        "run_ceiling_reached" => bool("false")
      ),
      indexes: [
        idx("mention_id"),
        idx("mention_id", unique: true, where: "(ended_at IS NULL)"),
        idx("workspace_id", "ends_at", where: "(ended_at IS NULL)")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("mention_id", "mentions") ]
    },
    "seat_capabilities" => {
      columns: OWNED.merge("seat_id" => uuid, "capability" => text),
      indexes: [ idx("seat_id", "capability", unique: true), idx("workspace_id", "capability") ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("seat_id", "seats") ]
    },
    "task_tags" => {
      columns: OWNED.merge(
        "task_id" => uuid,
        "target_task_id" => uuid(null: true),
        "kind" => text,
        "statement" => text(null: true),
        "state" => text(default: "'open'::text"),
        "revision" => int(default: "1"),
        "resolution_source" => text(null: true),
        "resolution_evidence" => jsonb(null: true),
        "resolution_event_id" => uuid(null: true),
        "downgrade_reason" => text(null: true),
        "added_by_kind" => text,
        "added_by_seat_id" => uuid(null: true),
        "added_at" => time(null: false),
        "removed_at" => time,
        "content_deleted_at" => time
      ),
      indexes: [
        idx("workspace_id"), idx("task_id"), idx("target_task_id"), idx("resolution_event_id"), idx("added_by_seat_id"),
        idx("task_id", "target_task_id", unique: true, where: "((target_task_id IS NOT NULL) AND (removed_at IS NULL))")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("target_task_id", "tasks"),
        fk("resolution_event_id", "events"), fk("added_by_seat_id", "seats")
      ]
    },
    "tag_release_exclusions" => {
      columns: OWNED.merge("task_id" => uuid, "seat_id" => uuid, "tag_revisions" => jsonb),
      indexes: [ idx("workspace_id"), idx("seat_id"), idx("task_id", "seat_id", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("seat_id", "seats") ]
    },
    "labels" => {
      columns: OWNED.merge("name" => text, "colour" => text, "removed_at" => time),
      indexes: [ idx("workspace_id", "lower(name)", unique: true, where: "(removed_at IS NULL)") ],
      foreign_keys: [ fk("workspace_id", "workspaces") ]
    },
    "task_labels" => {
      columns: OWNED.merge("task_id" => uuid, "label_id" => uuid),
      indexes: [ idx("workspace_id"), idx("label_id"), idx("task_id", "label_id", unique: true) ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("label_id", "labels") ]
    },
    "views" => {
      columns: OWNED.merge(
        "name" => text,
        "position" => int,
        "filters" => jsonb(default: "'{}'::jsonb"),
        "layout" => text,
        "grouping" => text(default: "'none'::text"),
        "sorting" => text,
        "default_key" => text(null: true)
      ),
      indexes: [
        idx("workspace_id", "position"),
        idx("workspace_id", "default_key", unique: true, where: "(default_key IS NOT NULL)")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces") ]
    },
    "task_steps" => {
      # `step_class`, not the PRD's "class": Active Record refuses an
      # attribute named `class`.
      columns: OWNED.merge(
        "task_id" => uuid,
        "round" => int,
        "kind" => text,
        "step_class" => text,
        "subject_kind" => text(null: true),
        "subject_id" => uuid(null: true),
        "seat_id" => uuid(null: true),
        "cause_kind" => text(null: true),
        "cause_rule_id" => uuid(null: true),
        "opened_at" => time(null: false),
        "closed_at" => time,
        "opening_event_id" => uuid,
        "closing_event_id" => uuid(null: true)
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("task_id"),
        idx("task_id", unique: true, where: "(closed_at IS NULL)"),
        idx("seat_id"),
        idx("cause_rule_id"),
        idx("opening_event_id"),
        idx("closing_event_id"),
        # FR-168: Analytics clips steps to a period by both ends.
        idx("workspace_id", "opened_at"),
        idx("workspace_id", "closed_at")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("task_id", "tasks"), fk("seat_id", "seats"),
        fk("cause_rule_id", "rules"), fk("opening_event_id", "events"), fk("closing_event_id", "events")
      ]
    },
    "briefing_acknowledgements" => {
      # `briefing_hash`, not `hash`: Active Record defines #hash.
      columns: OWNED.merge(
        "seat_id" => uuid,
        "task_id" => uuid,
        "review_id" => uuid(null: true),
        "lease_event_id" => uuid,
        "briefing_hash" => text,
        "acknowledged_at" => time(null: false)
      ).merge(CREATED),
      indexes: [
        idx("workspace_id"),
        idx("seat_id", "lease_event_id", "briefing_hash", unique: true),
        idx("task_id"),
        idx("review_id"),
        idx("lease_event_id")
      ],
      foreign_keys: [
        fk("workspace_id", "workspaces"), fk("seat_id", "seats"), fk("task_id", "tasks"),
        fk("review_id", "reviews"), fk("lease_event_id", "events")
      ]
    },
    "commands" => {
      columns: OWNED.merge(
        "caller_kind" => text,
        "caller_id" => uuid,
        "key" => text,
        "command" => text,
        "request_hash" => text,
        "pending_transition_id" => uuid(null: true),
        "outcome" => text,
        "refusal" => jsonb(null: true),
        "result" => jsonb(null: true),
        "notify" => bool("false"),
        "read_at" => time
      ).merge(STAMPS),
      indexes: [
        idx("workspace_id"),
        idx("caller_kind", "caller_id", "key", unique: true),
        idx("pending_transition_id")
      ],
      foreign_keys: [ fk("workspace_id", "workspaces"), fk("pending_transition_id", "pending_transitions") ]
    },
    "sweep_runs" => {
      columns: OWNED.merge(
        "ran_at" => time(null: false),
        "tasks_touched" => int,
        "workspace_timers_fired" => int
      ).merge(CREATED),
      indexes: [ idx("workspace_id", "ran_at") ],
      foreign_keys: [ fk("workspace_id", "workspaces") ]
    },
    # Milestone 3 plan HB-4: one row per dump. A dump is of the whole
    # database and the first is made before any workspace exists, so the
    # table has no workspace_id.
    "backup_runs" => {
      columns: ID.merge(
        "ran_at" => time(null: false),
        "file_name" => text,
        "bytes" => bigint
      ).merge(CREATED),
      indexes: [ idx("file_name", unique: true), idx("ran_at") ],
      foreign_keys: []
    }
  }.freeze

  # The tables with no workspace_id: the workspaces themselves, and the
  # backup history and the Imaginarium catalog shared across workspaces.
  NOT_OWNED = %w[workspaces backup_runs imaginarium_catalogs].freeze

  # Rails' own bookkeeping tables, not part of the Data model.
  RAILS_TABLES = %w[schema_migrations ar_internal_metadata].freeze

  # Column names a secret could hide behind (C20, C23). Only hashes of
  # tokens and the owner's password digest may be stored.
  SECRET_WORD = /(\A|_)(token|secret|password|passwd|keychain|api_key|private_key|settings_folder|cookie)(_|\z)/
  ALLOWED_SECRET_NAMES = %w[token_hash password_digest].freeze

  # Values a partial index names, and the registry list each must be in.
  INDEX_VALUES = {
    "credentials.kind = 'login'" => [ "login", "credential_kinds" ],
    "inbox_items.kind = 'orchestrator_offline'" => [ "orchestrator_offline", :needs_you_items ],
    "inbox_items.kind = 'agent_restart_failed'" => [ "agent_restart_failed", :needs_you_items ],
    "inbox_items.kind = 'no_reviewer_eligible'" => [ "no_reviewer_eligible", :needs_you_items ],
    "inbox_items.state = 'open'" => [ "open", "inbox_states" ],
    "pending_transitions.state = 'pending'" => [ "pending", "pending_transition_states" ],
    "credentials.state default 'active'" => [ "active", "credential_states" ],
    "tasks.priority default 'normal'" => [ "normal", "priorities" ],
    "criteria.state default 'open'" => [ "open", "criterion_states" ],
    "tasks waiting for a Finishing lease" => [ "finishing", "task_states" ],
    "questions.outcome default 'open'" => [ "open", "question_outcomes" ],
    "mentions.state default 'waiting'" => [ "waiting", "mention_states" ],
    "mentions.author_kind = 'seat'" => [ "seat", "chat_author_kinds" ],
    "task_tags.state default 'open'" => [ "open", "tag_states" ],
    "views.grouping default 'none'" => [ "none", "view_groupings" ],
    "actions.state default 'contracted'" => [ "contracted", "action_states" ],
    "jobs.state default 'queued'" => [ "queued", "job_states" ],
    "jobs live recommendations use kind 'propose_solutions'" => [ "propose_solutions", :job_kinds ],
    "jobs live recommendations include state 'claimed'" => [ "claimed", "job_states" ],
    "helper_requests.state default 'queued'" => [ "queued", "helper_request_states" ]
  }.freeze
end
