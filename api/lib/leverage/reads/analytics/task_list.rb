module Leverage
  module Reads
    module Analytics
      # The tasks behind one figure (FR-169; AnalyticsTaskList), under the
      # same period and project filter and by the same definitions as the
      # figure, every one of them, in the figure's order: most first for
      # time, spend and counts, longest open first for work in progress.
      #
      # Each row has the measure the figure sorts by: count for an event
      # count, seconds for a time (for a list of Done tasks, their time to
      # Done), tokens and spend for spend; the others are null. step_kind
      # lists a kind's time in the period after each task's Time in Ideas,
      # as Where the time went's row of that kind counts it, so the list
      # adds up to the row.
      module TaskList
        EVENT_FIGURES = {
          "added" => "task.created", "ready" => "task.ready", "done" => "task.done", "cancelled" => "task.cancelled",
          "returned" => "task.returned", "returned_for_rework" => "task.returned_for_rework",
          "released" => "task.released", "lease_expired" => "task.lease_expired", "reassigned" => "task.reassigned",
          "review_released" => "review.released", "review_lease_expired" => "review.lease_expired",
          "failed_reviews" => "review.failed"
        }.freeze

        module_function

        def call(query, figure, value)
          rows = query.rows(sql(query, figure, value), value: value)
          tasks = query.names.tasks(rows.map { |row| row.fetch("task_id") })
          { meta: query.meta, figure: figure, value: value, total: rows.size,
            tasks: rows.map do |row|
              { task: tasks.call(row.fetch("task_id")), state: query.names.task_state(row.fetch("task_id")),
                seconds: Numbers.number(row["seconds"]), count: (Numbers.integer(row["n"]) if row["n"]),
                tokens: (Numbers.integer(row["tokens"].to_i) if row["tokens"]), spend: Numbers.number(row["spend"]) }
            end }
        end

        def sql(query, figure, value)
          return events_sql(query, figure, value) if EVENT_FIGURES.key?(figure)

          case figure
          when "step_kind"
            <<~SQL
              WITH #{query.tasks_cte}, #{query.steps_cte}
              SELECT task_id, sum(work_us) / 1000000.0 AS seconds FROM psteps WHERE kind = :value
              GROUP BY task_id HAVING sum(work_us) > 0 ORDER BY seconds DESC, task_id
            SQL
          when "time_in_ideas"
            done_sql(query, "f.in_ideas", Query.seconds("f.created_at", "f.promoted_at"))
          when "done_in_rounds"
            done_sql(query, "done.round + 1 = CAST(:value AS integer)")
          when "done_at_first_review"
            done_sql(query, Reviews.first_review_condition("done.task_id"))
          when "rounds_exceeded"
            <<~SQL
              SELECT h.task_id, count(*) AS n FROM holds h JOIN tasks ft ON ft.id = h.task_id
              WHERE h.workspace_id = :w AND h.reason = 'rounds_exceeded' AND h.opened_at >= #{query.ps}
                AND ft.workspace_id = :w AND #{query.project_condition("ft.project_id")}
              GROUP BY h.task_id ORDER BY n DESC, h.task_id
            SQL
          when "spend"
            <<~SQL
              WITH #{Spend.reports_cte(query)}
              SELECT task_id, sum(tokens) AS tokens, sum(spend) AS spend FROM reports
              WHERE task_id IS NOT NULL AND subject_kind IS DISTINCT FROM 'job'
              GROUP BY task_id ORDER BY spend DESC, tokens DESC, task_id
            SQL
          when "over_cap"
            <<~SQL
              SELECT t.id AS task_id, t.spent AS spend FROM tasks t
              WHERE t.workspace_id = :w AND #{query.project_condition("t.project_id")}
                AND t.budget_cap IS NOT NULL AND t.spent >= t.budget_cap
              ORDER BY t.spent DESC, t.id
            SQL
          when "work_in_progress"
            <<~SQL
              WITH #{WorkInProgress.open_steps_cte(query)}
              SELECT task_id, seconds FROM open_steps WHERE (CAST(:value AS text) IS NULL OR kind = :value)
              ORDER BY opened_at, task_id
            SQL
          end
        end

        # A count of the figure's events per task.
        def events_sql(query, figure, value)
          condition = case figure
          when "added" then value ? "#{Throughput.added_by("pev")} = :value" : "TRUE"
          when "failed_reviews" then failed_condition(value)
          else "TRUE"
          end
          <<~SQL
            WITH #{query.task_events_cte([ EVENT_FIGURES.fetch(figure) ])}
            SELECT pev.task_id, count(*) AS n FROM pev WHERE #{condition}
            GROUP BY pev.task_id ORDER BY n DESC, pev.task_id
          SQL
        end

        def failed_condition(value)
          case value
          when nil then "TRUE"
          when "criteria" then "pev.payload->>'failed_rule_check_id' IS NULL"
          else
            "EXISTS (SELECT 1 FROM rule_checks rc WHERE rc.id = CAST(pev.payload->>'failed_rule_check_id' AS uuid) " \
              "AND rc.rule_id = CAST(:value AS uuid))"
          end
        end

        # The tasks Done in the period meeting the condition, by their time
        # to Done, or by seconds when given.
        def done_sql(query, condition, seconds = nil)
          <<~SQL
            WITH #{query.tasks_cte}, #{Reviews.done_cte(query)}
            SELECT done.task_id, #{seconds || Query.seconds("f.start_at", "done.effective_at")} AS seconds
            FROM done JOIN ftasks f ON f.task_id = done.task_id
            WHERE #{condition}
            ORDER BY seconds DESC NULLS LAST, done.task_id
          SQL
        end
      end
    end
  end
end
