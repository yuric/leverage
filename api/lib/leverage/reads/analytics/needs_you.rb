module Leverage
  module Reads
    module Analytics
      # The Needs you items and the questions of Waiting (FR-159).
      #
      # Needs you items opened in the period (inbox_items.opened_at) by
      # kind, with the median time from opened to resolved over those
      # resolved, and how many are still open. One about a project counts
      # for that project, one about a task for the task's project, one
      # about the workspace or an agent under All projects only (FR-156).
      #
      # Questions asked in the period (question.asked) by the basis of their
      # first question.answered, the median time to it, and how many have
      # none yet. They follow their task.
      module NeedsYou
        module_function

        def call(query)
          query.rows(<<~SQL).map do |row|
            SELECT i.kind, count(*) AS opened, count(*) FILTER (WHERE i.resolved_at IS NULL) AS still_open,
              #{Numbers.durations_sql(Query.seconds("i.opened_at", "i.resolved_at"))}
            FROM inbox_items i
            LEFT JOIN tasks t ON i.about_kind = 'task' AND t.id = i.about_id
            WHERE i.workspace_id = :w AND i.opened_at >= #{query.ps} AND (
              (i.about_kind = 'project' AND #{query.project_condition("i.about_id")})
              OR (i.about_kind = 'task' AND t.id IS NOT NULL AND #{query.project_condition("t.project_id")})
              OR (i.about_kind IN ('workspace', 'seat') AND #{query.only_all_projects}))
            GROUP BY i.kind ORDER BY count(*) DESC, i.kind
          SQL
            { kind: row.fetch("kind"), opened: Numbers.integer(row.fetch("opened")),
              still_open: Numbers.integer(row.fetch("still_open")), resolved: Numbers.durations(row) }
          end
        end

        def questions(query)
          rows = query.rows(<<~SQL)
            WITH #{query.tasks_cte}, #{query.task_events_cte(%w[question.asked])},
            answered AS (
              SELECT DISTINCT ON (subject_id) subject_id, effective_at, payload->>'basis' AS basis
              FROM events WHERE workspace_id = :w AND type = 'question.answered' ORDER BY subject_id, seq
            )
            SELECT GROUPING(a.basis) AS total, a.basis, count(*) AS n,
              #{Numbers.durations_sql(Query.seconds("pev.effective_at", "a.effective_at"))}
            FROM pev LEFT JOIN answered a ON a.subject_id = pev.subject_id
            GROUP BY GROUPING SETS ((a.basis), ())
          SQL
          total, by_basis = rows.partition { |row| Numbers.integer(row.fetch("total")) == 1 }
          total = total.first
          answered = by_basis.select { |row| row["basis"] }.sort_by { |row| row.fetch("basis") }
          { asked: Numbers.integer(total&.fetch("n")),
            by_basis: answered.map { |row| { basis: row.fetch("basis"), count: Numbers.integer(row.fetch("n")) } },
            not_answered: Numbers.integer(by_basis.find { |row| row["basis"].nil? }&.fetch("n")),
            answered: Numbers.durations(total) }
        end
      end
    end
  end
end
