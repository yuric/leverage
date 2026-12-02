module Leverage
  module Reads
    module Analytics
      # Outward actions (FR-166): the action events of the period on the
      # filter's tasks; approvals split by approver, the owner or the
      # orchestrator (the event's actor); the median time from an action's
      # last action.requested before its approval to that action.approved,
      # over the approvals of the period; and the approvals and the
      # orchestrator's answers the owner overturned.
      module OutwardActions
        COUNTED = { "action.requested" => :requested, "action.reported_done" => :reported_done,
                    "action.marked_done" => :marked_done, "action.waived" => :waived, "action.stopped" => :stopped,
                    "action.withdrawn" => :withdrawn, "action.revoked" => :revoked,
                    "action.overturn_recorded" => :approvals_overturned, "question.overturned" => :answers_overturned }.freeze

        module_function

        def call(query)
          types = COUNTED.keys + %w[action.approved]
          counts = query.rows(<<~SQL).to_h { |row| [ row.fetch("key"), Numbers.integer(row.fetch("n")) ] }
            WITH #{query.tasks_cte}, #{query.task_events_cte(types)}
            SELECT CASE WHEN type = 'action.approved' THEN type || ':' || actor_kind ELSE type END AS key, count(*) AS n
            FROM pev GROUP BY 1
          SQL
          { not_recorded_before: query.first_event_after_start(%w[action.requested]),
            **COUNTED.to_h { |type, field| [ field, counts.fetch(type, 0) ] },
            approved_by_owner: counts.fetch("action.approved:owner", 0),
            approved_by_orchestrator: counts.fetch("action.approved:seat", 0),
            to_approval: to_approval(query) }
        end

        def to_approval(query)
          row = query.one(<<~SQL)
            WITH #{query.tasks_cte}, #{query.task_events_cte(%w[action.approved])}
            SELECT #{Numbers.durations_sql(Query.seconds("r.effective_at", "pev.effective_at"))}
            FROM pev JOIN LATERAL (
              SELECT x.effective_at FROM events x
              WHERE x.workspace_id = :w AND x.task_id = pev.task_id AND x.type = 'action.requested'
                AND x.subject_id = pev.subject_id AND x.seq < pev.seq
              ORDER BY x.seq DESC LIMIT 1
            ) r ON TRUE
          SQL
          Numbers.durations(row)
        end
      end
    end
  end
end
