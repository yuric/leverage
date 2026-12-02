module Leverage
  module Reads
    module Analytics
      # Interruptions (FR-163): the credential.limit_reached events, and the
      # credential.signed_out events that name a seat, of the period, by
      # credential and by limit window; those of a job apart, by credential
      # and job kind, with no recovery time; and the recovery times of the
      # others, paired as RecoveryTimes pairs them, counted whole in the
      # period of their start.
      #
      # The pairing, from events alone: a credential.switched the start's
      # own command wrote for the same work ends it at once (handoff);
      # otherwise the first later event of the task, by a seat, of the
      # work's types (a review's, about that review, or the build work's)
      # ends it (seat_event); a task.done or task.cancelled first leaves it
      # not recovered; with none it is still open, measured to as_of. Each
      # length is rounded up to a whole second.
      #
      # It also shows the time tasks waited for an account (wait_limit, and
      # wait_ready caused by credential_limit, from TaskTime), the handoffs
      # by the credential the work left and the one that took it, and the
      # agents' restarts, which count under All projects only.
      module Interruptions
        STARTS = %w[credential.limit_reached credential.signed_out].freeze
        RESTARTS = { "seat.run_restart_queued" => :queued, "seat.run_restart_exhausted" => :exhausted,
                     "seat.run_restart_reset" => :reset }.freeze

        module_function

        # starts: the interruptions of the period under the filter; a start
        # about no task follows its recorded project when present.
        def starts_cte(query)
          <<~SQL
            starts AS (
              SELECT e.seq, e.task_id, e.subject_id AS credential_id, e.type, e.effective_at, e.at, e.command_id,
                e.payload->>'review_id' AS review_id, e.payload->>'job_id' AS job_id, e.payload->>'seat_id' AS seat_id,
                e.payload->>'window' AS limit_window
              FROM events e LEFT JOIN tasks t ON t.id = e.task_id
              WHERE e.workspace_id = :w AND e.type IN (#{query.quote_list(STARTS)}) AND e.effective_at >= #{query.ps}
                AND (e.type = 'credential.limit_reached' OR COALESCE(e.payload->>'seat_id', '') <> '')
                AND CASE WHEN e.task_id IS NULL AND e.project_id IS NULL THEN #{query.only_all_projects}
                  ELSE #{query.project_condition("COALESCE(t.project_id, e.project_id)")} END
            )
          SQL
        end

        # recoveries: each start that names no job and is about a task, with
        # ended_by (handoff, seat_event, not_recovered or null) and seconds.
        def recoveries_cte(query)
          build = query.quote_list(RecoveryTimes::BUILD)
          review = query.quote_list(RecoveryTimes::REVIEW)
          <<~SQL
            recoveries AS (
              SELECT s.*,
                CASE WHEN h.effective_at IS NOT NULL THEN 'handoff'
                  WHEN n.type IN ('task.done', 'task.cancelled') THEN 'not_recovered'
                  WHEN n.type IS NOT NULL THEN 'seat_event' END AS ended_by,
                GREATEST(CEIL(#{Query.seconds("s.effective_at",
                  "CASE WHEN h.effective_at IS NOT NULL THEN h.effective_at ELSE COALESCE(n.effective_at, #{query.now}) END")}), 0) AS seconds
              FROM starts s
              LEFT JOIN LATERAL (
                SELECT x.effective_at FROM events x
                WHERE x.workspace_id = :w AND x.task_id = s.task_id AND x.seq > s.seq AND x.type = 'credential.switched'
                  AND s.command_id IS NOT NULL AND x.command_id = s.command_id AND x.at = s.at
                  AND (x.payload->>'review_id') IS NOT DISTINCT FROM s.review_id
                ORDER BY x.seq LIMIT 1
              ) h ON TRUE
              LEFT JOIN LATERAL (
                SELECT x.type, x.effective_at FROM events x
                WHERE x.workspace_id = :w AND x.task_id = s.task_id AND x.seq > s.seq AND (
                  x.type IN ('task.done', 'task.cancelled')
                  OR (x.actor_kind = 'seat' AND s.review_id IS NOT NULL AND x.type IN (#{review})
                    AND x.subject_kind = 'review' AND x.subject_id::text = s.review_id)
                  OR (x.actor_kind = 'seat' AND s.review_id IS NULL AND x.type IN (#{build})
                    AND NOT (x.type = 'task.briefing_acknowledged' AND x.subject_kind IS NOT DISTINCT FROM 'review')))
                ORDER BY x.seq LIMIT 1
              ) n ON h.effective_at IS NULL
              WHERE s.job_id IS NULL AND s.task_id IS NOT NULL
            )
          SQL
        end

        def call(query, time)
          rows = query.rows(<<~SQL)
            WITH #{starts_cte(query)}
            SELECT 'credential' AS what, credential_id::text AS k1, type AS k2, count(*) AS n FROM starts GROUP BY credential_id, type
            UNION ALL
            SELECT 'window', limit_window, NULL, count(*) FROM starts
              WHERE type = 'credential.limit_reached' AND limit_window IS NOT NULL GROUP BY limit_window
            UNION ALL
            SELECT 'job', s.credential_id::text, j.kind, count(*) FROM starts s
              JOIN jobs j ON j.id = CAST(s.job_id AS uuid) WHERE s.job_id IS NOT NULL GROUP BY s.credential_id, j.kind
          SQL
          by = rows.group_by { |row| row.fetch("what") }
          credentials = query.names.credentials(rows.filter_map { |row| row.fetch("k1") if row.fetch("what") != "window" })
          count = ->(list, type) { Numbers.integer(list.find { |row| row.fetch("k2") == type }&.fetch("n")) }
          { not_recorded_before: query.first_event_after_start(STARTS),
            total: by.fetch("credential", []).sum { |row| Numbers.integer(row.fetch("n")) },
            by_credential: by.fetch("credential", []).group_by { |row| row.fetch("k1") }.map do |id, list|
              { credential: credentials.call(id), limits: count.call(list, "credential.limit_reached"),
                sign_outs: count.call(list, "credential.signed_out") }
            end,
            by_window: by.fetch("window", []).map { |row| { window: row.fetch("k1"), count: Numbers.integer(row.fetch("n")) } },
            jobs: by.fetch("job", []).map do |row|
              { credential: credentials.call(row.fetch("k1")), job_kind: row.fetch("k2"), count: Numbers.integer(row.fetch("n")) }
            end,
            recovery: recovery(query), wait_limit_seconds: time.kind_seconds("wait_limit"),
            wait_ready_credential_limit_seconds: time.ready_credential_limit_seconds,
            handoffs: handoffs(query), restarts: restarts(query) }
        end

        def recovery(query)
          ceiling = Workspace.where(id: query.workspace_id).pick(:recovery_time_ceiling_seconds)
          row = query.one(<<~SQL, ceiling: ceiling)
            WITH #{starts_cte(query)}, #{recoveries_cte(query)},
            recovered AS (SELECT seconds FROM recoveries WHERE ended_by IN ('handoff', 'seat_event'))
            SELECT
              (SELECT count(*) FROM recoveries WHERE ended_by = 'handoff') AS by_handoff,
              (SELECT count(*) FROM recoveries WHERE ended_by = 'seat_event') AS by_agent,
              (SELECT count(*) FROM recoveries WHERE ended_by = 'not_recovered') AS by_task_ending,
              (SELECT count(*) FROM recoveries WHERE ended_by IS NULL) AS still_open,
              (SELECT max(seconds) FROM recovered) AS longest,
              (SELECT count(*) FROM recovered WHERE seconds > CAST(:ceiling AS integer)) AS above,
              d.* FROM (SELECT #{Numbers.durations_sql("seconds")} FROM recovered) d
          SQL
          { by_handoff: Numbers.integer(row["by_handoff"]), by_agent: Numbers.integer(row["by_agent"]),
            by_task_ending: Numbers.integer(row["by_task_ending"]), still_open: Numbers.integer(row["still_open"]),
            durations: Numbers.durations(row), longest_seconds: Numbers.number(row["longest"]),
            ceiling_seconds: ceiling, above_ceiling: (Numbers.integer(row["above"]) if ceiling) }
        end

        # credential.switched of the period, by the credential the work left
        # and the one that took it; they follow their task.
        def handoffs(query)
          rows = query.rows(<<~SQL)
            SELECT e.payload->>'from_credential_id' AS from_id, e.subject_id::text AS to_id, count(*) AS n
            FROM events e LEFT JOIN tasks t ON t.id = e.task_id
            WHERE e.workspace_id = :w AND e.type = 'credential.switched' AND e.effective_at >= #{query.ps}
              AND CASE WHEN e.task_id IS NULL THEN #{query.only_all_projects} ELSE #{query.project_condition("t.project_id")} END
            GROUP BY 1, 2 ORDER BY count(*) DESC, 1, 2
          SQL
          credentials = query.names.credentials(rows.flat_map { |row| [ row.fetch("from_id"), row.fetch("to_id") ] })
          rows.map do |row|
            { from: credentials.call(row.fetch("from_id")), to: credentials.call(row.fetch("to_id")), count: Numbers.integer(row.fetch("n")) }
          end
        end

        # The agents' restarts of the period: an agent's, so All projects only.
        def restarts(query)
          counts = query.rows(<<~SQL).to_h { |row| [ row.fetch("type"), Numbers.integer(row.fetch("n")) ] }
            SELECT type, count(*) AS n FROM events
            WHERE workspace_id = :w AND type IN (#{query.quote_list(RESTARTS.keys)}) AND effective_at >= #{query.ps}
              AND #{query.only_all_projects}
            GROUP BY type
          SQL
          RESTARTS.to_h { |type, field| [ field, counts.fetch(type, 0) ] }
        end
      end
    end
  end
end
