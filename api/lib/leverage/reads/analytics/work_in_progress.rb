module Leverage
  module Reads
    module Analytics
      # Work in progress (FR-167): the tasks neither Done nor Cancelled at
      # the time of the read, whatever the period, under the project filter:
      # how many have each step kind open now, and the open steps longest
      # first, at most 20, each with the time since task_steps.opened_at.
      # Every count reads the same open steps, so the total, the counts by
      # kind and the drill-down's list agree (a task has one open step).
      module WorkInProgress
        TOP = 20

        module_function

        # open_steps: each unfinished task's open step under the filter.
        def open_steps_cte(query)
          <<~SQL
            open_steps AS (
              SELECT s.task_id, s.kind, s.opened_at,
                GREATEST(#{Query.seconds("s.opened_at", query.now)}, 0) AS seconds
              FROM task_steps s JOIN tasks t ON t.id = s.task_id
              WHERE s.workspace_id = :w AND s.closed_at IS NULL AND t.state NOT IN ('done', 'cancelled')
                AND #{query.project_condition("t.project_id")}
            )
          SQL
        end

        def call(query)
          kinds = query.rows(<<~SQL)
            WITH #{open_steps_cte(query)}
            SELECT kind, count(*) AS n FROM open_steps GROUP BY kind
          SQL
          tasks_open = Numbers.integer(query.one(<<~SQL).fetch("n"))
            WITH #{open_steps_cte(query)}
            SELECT count(DISTINCT task_id) AS n FROM open_steps
          SQL
          steps = query.rows(<<~SQL, top: TOP)
            WITH #{open_steps_cte(query)}
            SELECT task_id, kind, #{Query.text("opened_at")} AS opened_at, seconds FROM open_steps
            ORDER BY open_steps.opened_at, task_id LIMIT :top
          SQL
          tasks = query.names.tasks(steps.map { |row| row.fetch("task_id") })
          { tasks: tasks_open,
            by_kind: kinds.sort_by { |row| [ -Numbers.integer(row.fetch("n")), STEP_KINDS.index(row.fetch("kind")) ] }
              .map { |row| { step_kind: row.fetch("kind"), tasks: Numbers.integer(row.fetch("n")) } },
            open_steps: steps.map do |row|
              { task: tasks.call(row.fetch("task_id")), step_kind: row.fetch("kind"), opened_at: row.fetch("opened_at"),
                seconds: Numbers.number(row.fetch("seconds")) }
            end }
        end
      end
    end
  end
end
