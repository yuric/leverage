module Leverage
  module Reads
    module Analytics
      # What one Analytics read is cut by, and the SQL its sections share
      # (FR-155, FR-156). Built inside the read's Snapshot: as_of is the
      # database's clock read there, and every statement runs through #rows
      # with the same binds.
      #
      # Times travel as ISO 8601 text with microseconds and are cast in SQL,
      # so no bind loses precision or takes the session's zone. The period
      # starts at midnight of its first day in the request's zone, worked out
      # by PostgreSQL on local times, so a day across a change of clocks is
      # still one day; All time starts at -infinity.
      class Query
        # ISO 8601 with microseconds, as Shapes.time writes it. The colons
        # are chr(58), so sanitize_sql_array never reads :MI as a bind.
        TIME_FORMAT = %q{'YYYY-MM-DD"T"HH24' || chr(58) || 'MI' || chr(58) || 'SS.US"Z"'}.freeze

        attr_reader :workspace_id, :period, :time_zone, :project_id, :as_of_seq, :as_of, :period_start, :names

        def initialize(workspace_id, period:, time_zone:, project_id:, as_of_seq:, as_of: nil)
          @workspace_id = workspace_id
          @period = period
          @time_zone = time_zone
          @project_id = project_id
          @as_of_seq = as_of_seq
          @names = Names.new(workspace_id)
          @as_of = as_of ? as_of.utc.iso8601(6) : connection.select_value("SELECT #{Query.text("clock_timestamp()")}")
          @period_start = start_of_period
        end

        # A timestamptz expression as the read's ISO 8601 UTC text.
        def self.text(expression) = "to_char((#{expression}) AT TIME ZONE 'UTC', #{TIME_FORMAT})"

        # Figures one section works out and another reads, for this read.
        def memo = (@memo ||= {})

        def days = PERIODS.fetch(period)
        def all_time? = days.nil?
        def bucket = !all_time? && days <= DAY_BUCKETS_UP_TO ? "day" : "week"

        def project_scope
          return "all" if project_id.nil?

          project_id == :none ? "none" : "one"
        end

        def all_projects? = project_id.nil?

        def meta
          { period: period, time_zone: time_zone, project_scope: project_scope,
            project_id: (project_id unless project_id == :none), period_start: period_start, period_end: as_of,
            as_of: as_of, as_of_seq: as_of_seq, bucket: bucket }
        end

        # The rows of one statement, as Hashes with string keys. Binds: :w the
        # workspace, :ps the period's start (-infinity for All time), :as_of,
        # :tz the zone, :pid the project; extra adds a statement's own.
        def rows(sql, extra = {})
          connection.select_all(ActiveRecord::Base.sanitize_sql_array([ sql, binds.merge(extra) ])).to_a
        end

        def one(sql, extra = {}) = rows(sql, extra).first

        def binds
          { w: workspace_id, ps: period_start || "-infinity", as_of: as_of, tz: time_zone,
            pid: (project_id unless project_id == :none) }
        end

        # A condition on a project column under the filter: all, one or none.
        def project_condition(column)
          case project_scope
          when "all" then "TRUE"
          when "none" then "#{column} IS NULL"
          else "#{column} = CAST(:pid AS uuid)"
          end
        end

        # A figure about no task and no project (an agent's, the
        # workspace's) counts under All projects only.
        def only_all_projects = all_projects? ? "TRUE" : "FALSE"

        # The period's start and the read's time, as timestamptz.
        def ps = "CAST(:ps AS timestamptz)"
        def now = "CAST(:as_of AS timestamptz)"

        # ftasks: the tasks under the project filter, each with ideas_end,
        # the time its Time in Ideas ends (FR-157, rule 7): its
        # task.promoted for a task added to Ideas, infinity for an idea never
        # promoted, -infinity for a task added straight to Backlog; and
        # start_at, where its time to Done starts (task.promoted, or
        # task.created for a task added to Backlog), null for an idea never
        # promoted. The task page's Timing section splits its steps at the
        # same instant (TaskTimeline.ideas_end), from the same states.
        def tasks_cte
          ideas_states = TaskTimeline::IDEAS_STATES.map { |state| "'#{state}'" }.join(", ")
          <<~SQL
            ftasks AS MATERIALIZED (
              SELECT t.id AS task_id, t.project_id, t.state,
                CASE WHEN COALESCE(c.in_ideas, FALSE) THEN COALESCE(p.promoted_at, 'infinity'::timestamptz)
                  ELSE '-infinity'::timestamptz END AS ideas_end,
                CASE WHEN COALESCE(c.in_ideas, FALSE) THEN p.promoted_at ELSE c.created_at END AS start_at,
                COALESCE(c.in_ideas, FALSE) AS in_ideas, c.created_at, p.promoted_at
              FROM tasks t
              LEFT JOIN (
                SELECT task_id, bool_or(payload->>'state' IN (#{ideas_states})) AS in_ideas,
                  min(effective_at) AS created_at
                FROM events WHERE workspace_id = :w AND type = 'task.created' GROUP BY task_id
              ) c ON c.task_id = t.id
              LEFT JOIN (
                SELECT task_id, min(effective_at) AS promoted_at
                FROM events WHERE workspace_id = :w AND type = 'task.promoted' GROUP BY task_id
              ) p ON p.task_id = t.id
              WHERE t.workspace_id = :w AND #{project_condition("t.project_id")}
            )
          SQL
        end

        # psteps: the steps of ftasks with a part in the period, each with
        # work_us, its microseconds inside the period after the task's Time
        # in Ideas, and ideas_us, its microseconds inside the period within
        # it. An open step runs to as_of. Whole microseconds as bigint, the
        # times' own precision, so sums are exact and cheap (see micros).
        def steps_cte
          stop = "COALESCE(s.closed_at, #{now})"
          after = "GREATEST(s.opened_at, #{ps}, f.ideas_end)"
          from = "GREATEST(s.opened_at, #{ps})"
          until_ideas_end = "LEAST(#{stop}, f.ideas_end)"
          <<~SQL
            psteps AS (
              SELECT s.task_id, s.kind, s.step_class, s.round, s.subject_kind, s.subject_id, s.seat_id, s.cause_kind,
                s.cause_rule_id, s.opened_at, s.closed_at,
                CASE WHEN #{stop} > #{after} THEN #{Query.micros(after, stop)} ELSE 0 END AS work_us,
                CASE WHEN #{until_ideas_end} > #{from} THEN #{Query.micros(from, until_ideas_end)} ELSE 0 END AS ideas_us
              FROM task_steps s
              JOIN ftasks f ON f.task_id = s.task_id
              WHERE s.workspace_id = :w AND (s.closed_at IS NULL OR s.closed_at > #{ps})
            )
          SQL
        end

        # The whole microseconds from one finite timestamptz to a later one,
        # as bigint. date_part gives the interval's seconds as a double, exact
        # to far below a microsecond for any interval a log holds, and
        # rounding it to microseconds gives back the exact count (the times
        # are stored in microseconds); far cheaper than numeric arithmetic.
        def self.micros(from, to) = "CAST(round(date_part('epoch', (#{to}) - (#{from})) * 1000000) AS bigint)"

        # Events of the types, about the tasks under the project filter (the
        # tasks of ftasks), in the period: pev. It reads tasks itself rather
        # than ftasks, whose Time in Ideas columns cost a pass over every
        # task.created, so a statement that needs no such column leaves
        # ftasks out.
        def task_events_cte(types, name: "pev")
          <<~SQL
            #{name} AS (
              SELECT e.* FROM events e JOIN tasks ft ON ft.id = e.task_id
              WHERE e.workspace_id = :w AND e.type IN (#{quote_list(types)}) AND e.effective_at >= #{ps}
                AND ft.workspace_id = :w AND #{project_condition("ft.project_id")}
            )
          SQL
        end

        # The seconds of an interval between two timestamptz expressions,
        # as an exact numeric.
        def self.seconds(from, to) = "EXTRACT(EPOCH FROM (#{to}) - (#{from}))"

        def quote_list(values) = values.map { |value| connection.quote(value) }.join(", ")

        # The figure's not_recorded_before (FR-155): the effective time of
        # the workspace's first event of the types when it is after the
        # period's start; null for All time, or when none was written.
        def first_event_after_start(types)
          return nil if all_time?

          first = rows(<<~SQL).map { |row| row.fetch("first") }.compact.min
            SELECT (SELECT #{Query.text("effective_at")} FROM events
                    WHERE workspace_id = :w AND type = t.type ORDER BY effective_at LIMIT 1) AS first
            FROM unnest(ARRAY[#{quote_list(types)}]) AS t(type)
          SQL
          first if first && first > period_start
        end

        # The same for a table's own first time (task_steps, rule_checks).
        def first_row_after_start(table, column)
          return nil if all_time?

          first = one("SELECT #{Query.text("min(#{column})")} AS first FROM #{table} WHERE workspace_id = :w")["first"]
          first if first && first > period_start
        end

        # The chart's buckets: every day, or every week from Monday, from the
        # period's first (All time: the workspace's first event's) to as_of's,
        # each by its local start (a timestamp without zone) and its date.
        def buckets_cte
          unit = bucket
          from = all_time? ? "(SELECT effective_at FROM events WHERE workspace_id = :w ORDER BY seq LIMIT 1)" : ps
          <<~SQL
            buckets AS (
              SELECT gs AS local_start, to_char(gs, 'YYYY-MM-DD') AS start
              FROM generate_series(date_trunc('#{unit}', COALESCE(#{from}, #{now}) AT TIME ZONE :tz),
                date_trunc('#{unit}', #{now} AT TIME ZONE :tz), interval '1 #{unit}') AS gs
            )
          SQL
        end

        # The local start of the bucket an expression's time falls in.
        def bucket_of(expression) = "date_trunc('#{bucket}', (#{expression}) AT TIME ZONE :tz)"

        private

        def connection = ActiveRecord::Base.lease_connection

        # Midnight of the period's first day in the zone, as ISO text, or
        # nil for All time.
        def start_of_period
          return nil if all_time?

          connection.select_value(ActiveRecord::Base.sanitize_sql_array([ <<~SQL, { as_of: as_of, tz: time_zone, back: days - 1 } ]))
            SELECT #{Query.text("(date_trunc('day', CAST(:as_of AS timestamptz) AT TIME ZONE :tz)
              - make_interval(days => CAST(:back AS integer))) AT TIME ZONE :tz")}
          SQL
        end
      end
    end
  end
end
