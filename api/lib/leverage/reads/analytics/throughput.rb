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

        # One statement reads the period's task events once (tev, only the
        # columns the section needs) and counts them, charts them, and times
        # the tasks Done.
        def call(query)
          rows = query.rows(<<~SQL)
            WITH #{query.task_events_cte(TYPES)}, #{query.tasks_cte}, #{query.buckets_cte},
            tev AS MATERIALIZED (SELECT type, task_id, effective_at, #{added_by("pev")} AS added_by FROM pev),
            counted AS (
              SELECT #{query.bucket_of("effective_at")} AS local_start, type, count(*) AS n FROM tev
              WHERE type IN (#{query.quote_list(CHART.keys)}) GROUP BY 1, 2
            )
            SELECT 'count' AS what, CASE WHEN type = 'task.created' THEN 'added_' || added_by ELSE type END AS k1,
              NULL::text AS k2, count(*) AS n, NULL::bigint AS done_n, NULL::numeric AS done_median,
              NULL::numeric AS done_p90, NULL::bigint AS ideas_n, NULL::numeric AS ideas_median, NULL::numeric AS ideas_p90
            FROM tev GROUP BY 2
            UNION ALL
            SELECT 'bucket', b.start, c.type, c.n, NULL, NULL, NULL, NULL, NULL, NULL
            FROM buckets b LEFT JOIN counted c ON c.local_start = b.local_start
            UNION ALL
            SELECT 'durations', NULL, NULL, NULL,
              #{Numbers.durations_sql(Query.seconds("f.start_at", "tev.effective_at"), "done_")},
              #{Numbers.durations_sql("CASE WHEN f.in_ideas THEN #{Query.seconds("f.created_at", "f.promoted_at")} END", "ideas_")}
            FROM tev JOIN ftasks f ON f.task_id = tev.task_id WHERE tev.type = 'task.done'
          SQL
          by = rows.group_by { |row| row.fetch("what") }
          counts = by.fetch("count", []).to_h { |row| [ row.fetch("k1"), Numbers.integer(row.fetch("n")) ] }
          durations = by.fetch("durations").first
          { not_recorded_before: query.first_event_after_start(%w[task.created]),
            added: added(counts), **COUNTED.to_h { |type| [ type.delete_prefix("task.").to_sym, counts.fetch(type, 0) ] },
            buckets: buckets(by.fetch("bucket", [])),
            time_to_done: Numbers.durations(durations, "done_"), time_in_ideas: Numbers.durations(durations, "ideas_") }
        end

        def added(counts)
          by = ADDED_BY.to_h { |who| [ who, counts.fetch("added_#{who}", 0) ] }
          { total: by.values.sum, by_owner: by.fetch("owner"), from_gallery: by.fetch("gallery"), by_agent: by.fetch("agent") }
        end

        # Each day or week of the chart in order (a start is YYYY-MM-DD),
        # with its counts.
        def buckets(rows)
          rows.sort_by { |row| row.fetch("k1") }.group_by { |row| row.fetch("k1") }.map do |start, list|
            bucket = { start: start, **CHART.values.to_h { |name| [ name.to_sym, 0 ] } }
            list.each { |row| bucket[CHART.fetch(row["k2"]).to_sym] = Numbers.integer(row["n"]) if row["k2"] }
            bucket
          end
        end
      end
    end
  end
end
