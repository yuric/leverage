module Leverage
  module Reads
    module Analytics
      # Reviews (FR-161): the review.passed and review.failed events of the
      # period on the filter's tasks, where each failed review was counted,
      # by reviewer and by builder; for the tasks Done in the period, their
      # rounds and the share Done at the first review; and escalations,
      # rounds_exceeded holds, released and expired reviews.
      #
      # A failed review counts under the rule of its failed_rule_check_id
      # (a failed check at task.before_done), else under criteria. The
      # reviewer is reviews.reviewer_seat_id of the review it names; the
      # builder the actor of that round's task.submitted. The rounds a task
      # took are the round of its task.done plus one: rounds start at 0, and
      # a task Done at the first review took one (AnalyticsRoundCount's
      # round is at least 1). A reviewer's notes are never read.
      module Reviews
        VERDICTS = %w[review.passed review.failed].freeze
        COUNTED = %w[task.reassigned review.released review.lease_expired].freeze

        module_function

        # first_review: the tasks whose first review passed with no
        # review.failed, no task.returned_for_rework and no failed check at
        # task.before_done, in one pass over those events.
        def first_review_cte
          <<~SQL
            first_review AS (
              SELECT task_id FROM events
              WHERE workspace_id = :w AND type IN ('review.passed', 'review.failed', 'task.returned_for_rework')
              GROUP BY task_id HAVING bool_and(type = 'review.passed')
              EXCEPT
              SELECT task_id FROM rule_checks
              WHERE workspace_id = :w AND hook = 'task.before_done' AND result = 'failed' AND task_id IS NOT NULL
            )
          SQL
        end

        # Whether a task (the SQL expression of its id) was Done at the
        # first review; the statement has first_review_cte.
        def first_review_condition(task_id) = "#{task_id} IN (SELECT task_id FROM first_review)"

        # verdicts: the verdict events of the period with their review's
        # reviewer and round and the builder of that round.
        def verdicts_cte(query)
          <<~SQL
            #{query.task_events_cte(VERDICTS, name: "vev")},
            verdicts AS (
              SELECT vev.type, vev.task_id, vev.payload->>'failed_rule_check_id' AS failed_rule_check_id,
                r.reviewer_seat_id, b.actor_id AS builder_seat_id
              FROM vev
              LEFT JOIN reviews r ON vev.subject_kind = 'review' AND r.id = vev.subject_id
              LEFT JOIN LATERAL (
                SELECT s.actor_id FROM events s
                WHERE s.workspace_id = :w AND s.task_id = vev.task_id AND s.type = 'task.submitted'
                  AND s.round = COALESCE(r.round, vev.round) AND s.seq < vev.seq AND s.actor_kind = 'seat'
                ORDER BY s.seq DESC LIMIT 1
              ) b ON TRUE
            )
          SQL
        end

        # done: the tasks Done in the period with the round and time of
        # task.done; and first_review, for first_review_condition.
        def done_cte(query)
          <<~SQL
            #{query.task_events_cte(%w[task.done], name: "dev")},
            done AS (SELECT DISTINCT ON (task_id) task_id, round, effective_at FROM dev ORDER BY task_id, seq DESC),
            #{first_review_cte}
          SQL
        end

        def call(query)
          rows = query.rows(<<~SQL)
            WITH #{query.tasks_cte}, #{verdicts_cte(query)}
            SELECT 'verdict' AS what, type AS k1, NULL AS k2, count(*) AS n FROM verdicts GROUP BY type
            UNION ALL
            SELECT 'failed_rule', rc.rule_id::text, NULL, count(*) FROM verdicts v
              JOIN rule_checks rc ON rc.id = CAST(v.failed_rule_check_id AS uuid)
              WHERE v.type = 'review.failed' GROUP BY rc.rule_id
            UNION ALL
            SELECT 'failed_criteria', NULL, NULL, count(*) FROM verdicts WHERE type = 'review.failed' AND failed_rule_check_id IS NULL
            UNION ALL
            SELECT 'reviewer', reviewer_seat_id::text, type, count(*) FROM verdicts
              WHERE reviewer_seat_id IS NOT NULL GROUP BY reviewer_seat_id, type
            UNION ALL
            SELECT 'builder', builder_seat_id::text, NULL, count(*) FROM verdicts
              WHERE type = 'review.failed' AND builder_seat_id IS NOT NULL GROUP BY builder_seat_id
          SQL
          by = rows.group_by { |row| row.fetch("what") }
          count = ->(what, key = nil) { Numbers.integer(by.fetch(what, []).find { |row| key.nil? || row.fetch("k1") == key }&.fetch("n")) }
          rules = query.names.rules(by.fetch("failed_rule", []).map { |row| row.fetch("k1") })
          seats = query.names.seats(by.fetch("reviewer", []).map { |row| row.fetch("k1") } + by.fetch("builder", []).map { |row| row.fetch("k1") })
          events = event_counts(query)
          { not_recorded_before: query.first_event_after_start(VERDICTS),
            passed: count.call("verdict", "review.passed"), failed: count.call("verdict", "review.failed"),
            failed_under_criteria: count.call("failed_criteria"),
            failed_by_rule: by.fetch("failed_rule", []).map { |row| { rule: rules.call(row.fetch("k1")), count: Numbers.integer(row.fetch("n")) } }
              .sort_by { |row| -row.fetch(:count) },
            by_reviewer: by.fetch("reviewer", []).group_by { |row| row.fetch("k1") }.map do |seat_id, list|
              verdict = ->(type) { Numbers.integer(list.find { |row| row.fetch("k2") == type }&.fetch("n")) }
              { seat: seats.call(seat_id), passed: verdict.call("review.passed"), failed: verdict.call("review.failed") }
            end,
            failed_by_builder: by.fetch("builder", []).map { |row| { seat: seats.call(row.fetch("k1")), count: Numbers.integer(row.fetch("n")) } }
              .sort_by { |row| -row.fetch(:count) },
            **done(query), reassigned: events.fetch("task.reassigned", 0), rounds_exceeded: rounds_exceeded(query),
            review_released: events.fetch("review.released", 0), review_lease_expired: events.fetch("review.lease_expired", 0) }
        end

        def event_counts(query)
          query.rows(<<~SQL).to_h { |row| [ row.fetch("type"), Numbers.integer(row.fetch("n")) ] }
            WITH #{query.tasks_cte}, #{query.task_events_cte(COUNTED)}
            SELECT type, count(*) AS n FROM pev GROUP BY type
          SQL
        end

        def done(query)
          rows = query.rows(<<~SQL)
            WITH #{query.tasks_cte}, #{done_cte(query)}
            SELECT round + 1 AS round, count(*) AS tasks,
              count(*) FILTER (WHERE #{first_review_condition("done.task_id")}) AS first
            FROM done GROUP BY round ORDER BY round
          SQL
          tasks = rows.sum { |row| Numbers.integer(row.fetch("tasks")) }
          first = rows.sum { |row| Numbers.integer(row.fetch("first")) }
          { done_rounds: rows.map { |row| { round: Numbers.integer(row.fetch("round")), tasks: Numbers.integer(row.fetch("tasks")) } },
            done_at_first_review: { tasks: first, of: tasks, share: Numbers.share(first, tasks) } }
        end

        # Holds opened in the period with reason rounds_exceeded.
        def rounds_exceeded(query)
          Numbers.integer(query.one(<<~SQL).fetch("n"))
            WITH #{query.tasks_cte}
            SELECT count(*) AS n FROM holds h JOIN ftasks f ON f.task_id = h.task_id
            WHERE h.workspace_id = :w AND h.reason = 'rounds_exceeded' AND h.opened_at >= #{query.ps}
          SQL
        end
      end
    end
  end
end
