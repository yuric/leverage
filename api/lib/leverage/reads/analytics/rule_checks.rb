module Leverage
  module Reads
    module Analytics
      # Rule checks (FR-162): one row per rule whose checks count in the
      # period, by RuleTiming's arithmetic in set-based SQL.
      #
      # A check counts whole in the period that holds its first attempt's
      # queued_at, or its created_at when it has no attempt (FR-156), under
      # rule_checks.project_id. Its attempts are RuleTiming's: its
      # rule_check_attempts with their job's end, or, for a question routing
      # check sent to the orchestrator, the question jobs that carried the
      # work. Queue time is started (or ended) minus queued, run time ended
      # minus started, an open interval to as_of.
      #
      # How long a rule held tasks up: blocked_seconds is, for each blocking
      # check credited with its pending transition (the one that ended
      # last), its first queued to its last end less its task's wait_owner
      # time inside that interval, counted with the check; wait_owner_seconds
      # and wait_review_seconds are steps clipped to the period: wait_owner
      # under a hold a failed or errored check of the rule opened, and
      # wait_review naming the rule as cause.
      #
      # Tokens and spend are the cost.reported events whose subject is a job
      # of its checks, whenever reported (not jobs.tokens): over All time the
      # rule_check work of Spend, which counts a report by its own time.
      module RuleChecks
        CHECK_HOLDS = RuleTiming::CHECK_HOLDS

        module_function

        # tchecks: every check of the workspace with its anchor (first
        # queued, else created) and whether it counts (counted); timed: the
        # attempts RuleTiming times, with ended_at (the job's end read only
        # for an attempt with no end of its own).
        def checks_cte(query)
          <<~SQL
            first_attempts AS (
              SELECT DISTINCT ON (rule_check_id) rule_check_id, queued_at FROM rule_check_attempts
              WHERE workspace_id = :w ORDER BY rule_check_id, attempt_number
            ),
            tchecks AS MATERIALIZED (
              SELECT rc.id, rc.rule_id, rc.task_id, rc.project_id, rc.result, rc.overridden_at, rc.created_at,
                rc.pending_transition_id, rc.rule_version_id,
                CASE WHEN rc.hook = 'question.asked' AND rc.subject_kind = 'question' AND rc.result = 'applied'
                  AND rc.effect = 'to_orchestrator' THEN EXISTS (
                    SELECT 1 FROM jobs j WHERE j.workspace_id = rc.workspace_id AND j.task_id = rc.task_id
                      AND j.target_id = rc.subject_id AND j.kind = 'question' AND j.target_kind = 'question')
                  ELSE FALSE END AS routed,
                COALESCE(fa.queued_at, rc.created_at) AS anchor
              FROM rule_checks rc
              LEFT JOIN first_attempts fa ON fa.rule_check_id = rc.id
              WHERE rc.workspace_id = :w
            ),
            pchecks AS (
              SELECT * FROM tchecks WHERE anchor >= #{query.ps} AND #{query.project_condition("project_id")}
            ),
            timed AS MATERIALIZED (
              SELECT a.rule_check_id, a.attempt_number, a.queued_at, a.started_at,
                COALESCE(a.finished_at, (SELECT j.finished_at FROM jobs j WHERE j.id = a.job_id)) AS ended_at,
                a.created_at AS tiebreak, a.id AS tie_id
              FROM rule_check_attempts a
              JOIN tchecks c ON c.id = a.rule_check_id AND NOT c.routed
              UNION ALL
              SELECT c.id, j.attempt_number, j.queued_at, j.claimed_at, j.finished_at, j.queued_at, j.id
              FROM tchecks c
              JOIN rule_checks rc ON rc.id = c.id
              JOIN jobs j ON j.workspace_id = rc.workspace_id AND j.task_id = rc.task_id AND j.target_id = rc.subject_id
                AND j.kind = 'question' AND j.target_kind = 'question'
              WHERE c.routed
            )
          SQL
        end

        # time: the read's TaskTime, whose rule_waits are the wait_owner and
        # wait_review parts.
        def call(query, time)
          rows = query.rows(<<~SQL)
            WITH #{checks_cte(query)},
            attempt_times AS (
              SELECT c.rule_id,
                CASE WHEN COALESCE(t.started_at, t.ended_at, #{query.now}) > t.queued_at
                  THEN #{Query.micros("t.queued_at", "COALESCE(t.started_at, t.ended_at, #{query.now})")} ELSE 0 END AS queue_us,
                CASE WHEN t.started_at IS NULL THEN NULL
                  WHEN COALESCE(t.ended_at, #{query.now}) > t.started_at
                  THEN #{Query.micros("t.started_at", "COALESCE(t.ended_at, #{query.now})")} ELSE 0 END AS run_us
              FROM timed t JOIN pchecks c ON c.id = t.rule_check_id
            ),
            attempt_rows AS (
              SELECT rule_id, count(*) AS attempts, sum(queue_us) AS queue_sum, count(queue_us) AS queue_n,
                sum(run_us) AS run_sum, count(run_us) AS run_n
              FROM attempt_times GROUP BY rule_id
            ),
            ends AS (
              SELECT rule_check_id,
                (array_agg(queued_at ORDER BY attempt_number, queued_at, tie_id))[1] AS first_queued,
                (array_agg(ended_at ORDER BY attempt_number DESC, queued_at DESC, tie_id DESC))[1] AS last_ended
              FROM timed GROUP BY rule_check_id
            ),
            spans AS (
              SELECT c.id, c.rule_id, c.task_id, c.pending_transition_id, c.created_at,
                COALESCE(en.first_queued, c.created_at) AS span_from,
                GREATEST(COALESCE(en.last_ended, #{query.now}), COALESCE(en.first_queued, c.created_at)) AS span_to
              FROM tchecks c
              JOIN rule_versions v ON v.id = c.rule_version_id AND v.kind = 'gate' AND v.on_fail = 'block'
              LEFT JOIN ends en ON en.rule_check_id = c.id
              WHERE c.pending_transition_id IS NOT NULL
            ),
            credited AS (
              SELECT DISTINCT ON (pending_transition_id) * FROM spans
              ORDER BY pending_transition_id, span_to DESC, created_at DESC, id DESC
            ),
            blocked AS (
              SELECT cr.rule_id, sum(#{Query.seconds("cr.span_from", "cr.span_to")} - COALESCE((
                SELECT sum(#{Query.seconds("GREATEST(s.opened_at, cr.span_from)", "LEAST(COALESCE(s.closed_at, #{query.now}), cr.span_to)")})
                FROM task_steps s WHERE s.task_id = cr.task_id AND s.kind = 'wait_owner'
                  AND LEAST(COALESCE(s.closed_at, #{query.now}), cr.span_to) > GREATEST(s.opened_at, cr.span_from)
              ), 0)) AS seconds
              FROM credited cr JOIN pchecks p ON p.id = cr.id GROUP BY cr.rule_id
            ),
            spend AS (
              SELECT c.rule_id, sum((e.payload->>'tokens')::numeric) AS tokens, sum((e.payload->>'spend')::numeric) AS spend
              FROM events e
              JOIN (SELECT DISTINCT a.job_id, c.rule_id FROM rule_check_attempts a JOIN pchecks c ON c.id = a.rule_check_id
                    WHERE a.job_id IS NOT NULL) c ON c.job_id = e.subject_id
              WHERE e.workspace_id = :w AND e.type = 'cost.reported' AND e.subject_kind = 'job'
              GROUP BY c.rule_id
            ),
            results AS (
              SELECT rule_id, COALESCE(result, CASE WHEN overridden_at IS NOT NULL THEN 'overridden' ELSE 'unfinished' END) AS result,
                count(*) AS n, count(overridden_at) AS overrides
              FROM pchecks GROUP BY 1, 2
            )
            SELECT r.rule_id, r.result, r.n, r.overrides, ar.attempts, ar.queue_sum, ar.queue_n, ar.run_sum, ar.run_n,
              b.seconds AS blocked, sp.tokens, sp.spend
            FROM results r
            LEFT JOIN attempt_rows ar ON ar.rule_id = r.rule_id
            LEFT JOIN blocked b ON b.rule_id = r.rule_id
            LEFT JOIN spend sp ON sp.rule_id = r.rule_id
          SQL
          by_rule = rows.group_by { |row| row.fetch("rule_id") }
          ordered = Reads::Rules.ordered(Rule.where(workspace_id: query.workspace_id, id: by_rule.keys).to_a).map(&:id)
          refs = query.names.rules(ordered)
          waits = time.rule_waits
          { not_recorded_before: query.first_row_after_start("rule_checks", "created_at"),
            rules: ordered.map { |rule_id| row(refs.call(rule_id), by_rule.fetch(rule_id), waits.fetch(rule_id, [ 0r, 0r ])) } }
        end

        def row(ref, rows, (owner, review))
          first = rows.first
          blocked = Numbers.exact(first["blocked"] || 0)
          average = ->(sum, n) { Numbers.integer(n).zero? ? nil : Numbers.number(Numbers.seconds_of_micros(sum) / Numbers.integer(n)) }
          { rule: ref, attempts: Numbers.integer(first["attempts"]),
            average_queue_seconds: average.call(first["queue_sum"], first["queue_n"]),
            average_run_seconds: average.call(first["run_sum"], first["run_n"]),
            held_up_seconds: Numbers.number(blocked + owner + review), blocked_seconds: Numbers.number(blocked),
            wait_owner_seconds: Numbers.number(owner), wait_review_seconds: Numbers.number(review),
            tokens: Numbers.integer(first["tokens"]&.to_i), spend: Numbers.number(first["spend"] || 0),
            results: rows.map { |result| { result: result.fetch("result"), count: Numbers.integer(result.fetch("n")) } }
              .sort_by { |result| -result.fetch(:count) },
            overrides: rows.sum { |result| Numbers.integer(result.fetch("overrides")) } }
        end
      end
    end
  end
end
