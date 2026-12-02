module Leverage
  module Reads
    module Analytics
      # Throughput (FR-157): the task events of the period, task.created by
      # who added the task, a chart by day or week, and for the tasks Done in
      # the period their time to Done and their Time in Ideas.
      #
      # Who added a task: from the gallery when task.created carries an
      # imaginarium_entry, else an agent when a seat is its actor, else the
      # owner. Time to Done is rule 7's: from task.promoted, or task.created
      # for a task added straight to Backlog, to task.done; the steps touch
      # end to end, so it is the sum of the task's steps after its Time in
      # Ideas. Time in Ideas is task.created to task.promoted, over the Done
      # tasks that were added to Ideas.
      module Throughput
        COUNTED = %w[task.ready task.done task.cancelled task.returned task.returned_for_rework task.released
                     task.lease_expired].freeze
        TYPES = ([ "task.created" ] + COUNTED).freeze
        CHART = { "task.created" => "added", "task.ready" => "ready", "task.done" => "done", "task.cancelled" => "cancelled" }.freeze

        module_function

        # The SQL of who added a task, from its task.created row e.
        def added_by(alias_name = "e")
          "CASE WHEN #{alias_name}.payload->>'imaginarium_entry' IS NOT NULL THEN 'gallery' " \
            "WHEN #{alias_name}.actor_kind = 'seat' THEN 'agent' ELSE 'owner' END"
        end

        def call(query)
          counts = query.rows(<<~SQL).to_h { |row| [ row.fetch("key"), Numbers.integer(row.fetch("n")) ] }
            WITH #{query.tasks_cte}, #{query.task_events_cte(TYPES)}
            SELECT CASE WHEN type = 'task.created' THEN 'added_' || #{added_by("pev")} ELSE type END AS key, count(*) AS n
            FROM pev GROUP BY 1
          SQL
          { not_recorded_before: query.first_event_after_start(%w[task.created]),
            added: added(counts), **COUNTED.to_h { |type| [ type.delete_prefix("task.").to_sym, counts.fetch(type, 0) ] },
            buckets: buckets(query), **done_durations(query) }
        end

        def added(counts)
          by = ADDED_BY.to_h { |who| [ who, counts.fetch("added_#{who}", 0) ] }
          { total: by.values.sum, by_owner: by.fetch("owner"), from_gallery: by.fetch("gallery"), by_agent: by.fetch("agent") }
        end

        def buckets(query)
          rows = query.rows(<<~SQL)
            WITH #{query.tasks_cte}, #{query.task_events_cte(CHART.keys)}, #{query.buckets_cte},
            counted AS (SELECT #{query.bucket_of("effective_at")} AS local_start, type, count(*) AS n FROM pev GROUP BY 1, 2)
            SELECT b.start, c.type, c.n FROM buckets b LEFT JOIN counted c ON c.local_start = b.local_start
            ORDER BY b.local_start
          SQL
          rows.group_by { |row| row.fetch("start") }.map do |start, list|
            bucket = { start: start, **CHART.values.to_h { |name| [ name.to_sym, 0 ] } }
            list.each { |row| bucket[CHART.fetch(row["type"]).to_sym] = Numbers.integer(row["n"]) if row["type"] }
            bucket
          end
        end

        # time_to_done and time_in_ideas of the tasks Done in the period.
        def done_durations(query)
          row = query.one(<<~SQL)
            WITH #{query.tasks_cte}, #{query.task_events_cte(%w[task.done])}
            SELECT #{Numbers.durations_sql(Query.seconds("f.start_at", "pev.effective_at"), "done_")},
              #{Numbers.durations_sql("CASE WHEN f.in_ideas THEN #{Query.seconds("f.created_at", "f.promoted_at")} END", "ideas_")}
            FROM pev JOIN ftasks f ON f.task_id = pev.task_id
          SQL
          { time_to_done: Numbers.durations(row, "done_"), time_in_ideas: Numbers.durations(row, "ideas_") }
        end
      end
    end
  end
end
