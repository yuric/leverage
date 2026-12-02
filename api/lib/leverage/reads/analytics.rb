module Leverage
  module Reads
    # get_analytics (FR-155 to FR-169; docs/analytics/PRD.md): the Analytics
    # section's figures for a period, the Mac's time zone and a project, or
    # with a figure the tasks behind it. Every figure is a sum, a count, a
    # median or a list over rows already written: the event log, task_steps,
    # rule_checks and their attempts, holds, reviews, jobs and inbox_items.
    #
    # One Snapshot (FR-168): every statement runs in one read-only,
    # repeatable-read transaction, so the figures, as_of and as_of_seq are
    # one moment of the log. Each section is a few set-based statements over
    # the whole workspace; nothing loops per task or per check, and the
    # per-task and per-rule reads (TaskTimeline, RuleTiming, RecoveryTimes)
    # are not called. Their arithmetic is repeated in SQL where the PRD
    # says the definitions match, and test/queries/analytics_traces_test.rb
    # holds the two to the same answers on every golden trace (FR-169).
    #
    # How a figure counts against the period (FR-156):
    #
    # - a step for its part inside [period start, as_of], an open one to
    #   as_of; the part of a task's steps before its task.promoted (Time in
    #   Ideas, or all of them for an idea never promoted) is apart;
    # - an event when its effective_at is at or after the period's start;
    # - a rule check whole, by its first attempt's queued_at, else its
    #   rule_checks.created_at;
    # - a recovery time whole, by its start.
    #
    # The project filter (FR-156): a task's figures follow tasks.project_id
    # now; spend the project_id of its cost.reported; rule checks
    # rule_checks.project_id; Needs you items their project, their task's,
    # or All projects only. A figure with no task and no project of its own
    # (an agent's restarts, a job about no task) counts under All projects
    # only.
    #
    # It writes no event and changes no state: the snapshot is read only.
    module Analytics
      # The period by its days, ending today; nil is All time (FR-155).
      PERIODS = { "today" => 1, "last_7_days" => 7, "last_30_days" => 30, "last_90_days" => 90, "all_time" => nil }.freeze
      # Charts by day up to this many days, by week (from Monday) beyond.
      DAY_BUCKETS_UP_TO = 31

      STEP_KINDS = Contract.registry.fetch("step_kinds").freeze
      ADDED_BY = %w[owner gallery agent].freeze

      # The figures a drill-down lists (FR-169), each with the values it
      # takes: :none, :optional or :required, and how a value is checked.
      FIGURES = {
        "added" => [ :optional, ADDED_BY ], "ready" => [ :none ], "done" => [ :none ], "cancelled" => [ :none ],
        "returned" => [ :none ], "returned_for_rework" => [ :none ], "released" => [ :none ],
        "lease_expired" => [ :none ], "step_kind" => [ :required, STEP_KINDS ], "time_in_ideas" => [ :none ],
        "done_in_rounds" => [ :required, :round ], "done_at_first_review" => [ :none ],
        "failed_reviews" => [ :optional, :criteria_or_rule ], "reassigned" => [ :none ],
        "rounds_exceeded" => [ :none ], "review_released" => [ :none ], "review_lease_expired" => [ :none ],
        "spend" => [ :none ], "over_cap" => [ :none ], "work_in_progress" => [ :optional, STEP_KINDS ]
      }.freeze

      UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
      MAX_ROUND = 1_000_000

      module_function

      # The figures (Analytics), or with figure the tasks behind it
      # (AnalyticsTaskList). project_id is nil for All projects, :none for
      # No project, or a project's id. Raises ActiveRecord::RecordNotFound
      # for an unknown workspace.
      #
      # as_of: - the time of the read; nil is the database's clock, read
      #          inside the snapshot. A test gives one to fix the period.
      def call(workspace_id, period:, time_zone:, project_id: nil, figure: nil, value: nil, as_of: nil)
        Snapshot.call(workspace_id) do |as_of_seq|
          # For this transaction only: no JIT, because the statements are
          # long and their row estimates rough, so PostgreSQL would compile
          # them on every read, which on the speed seed costs seconds and
          # saves milliseconds; and room for the sorts (the spend's work
          # streams) in memory rather than on disk.
          ActiveRecord::Base.lease_connection.execute("SET LOCAL jit = off")
          ActiveRecord::Base.lease_connection.execute("SET LOCAL work_mem = '32MB'")
          query = Query.new(workspace_id, period: period, time_zone: time_zone, project_id: project_id,
            as_of_seq: as_of_seq, as_of: as_of)
          figure ? TaskList.call(query, figure, value) : figures(query)
        end
      end

      def figures(query)
        time = TaskTime.new(query)
        rule_checks = RuleChecks.call(query, time)
        { meta: query.meta, throughput: Throughput.call(query), time: time.time, waiting: time.waiting,
          criteria: time.criteria, reviews: Reviews.call(query), rule_checks: rule_checks,
          interruptions: Interruptions.call(query, time), spend: Spend.call(query), agents: Agents.call(query, time),
          outward_actions: OutwardActions.call(query), work_in_progress: WorkInProgress.call(query) }
      end

      # Whether PostgreSQL knows the name (pg_timezone_names), as the read's
      # AT TIME ZONE needs it to: an IANA zone such as America/Los_Angeles.
      # The names are read once per process and kept.
      def time_zone?(zone)
        return false unless zone.is_a?(String) && zone.size.between?(1, 64) && zone.match?(%r{\A[A-Za-z0-9_+\-/]+\z})

        time_zone_names.include?(zone)
      end

      def time_zone_names
        @time_zone_names ||= ActiveRecord::Base.lease_connection.select_values("SELECT name FROM pg_timezone_names").to_set.freeze
      end

      # Why value does not fit figure (400 malformed), or nil when it does.
      def value_problem(figure, value)
        takes, check = FIGURES.fetch(figure)
        return (value ? "#{figure} takes no value" : nil) if takes == :none
        return "#{figure} needs a value" if value.nil? && takes == :required
        return nil if value.nil?

        ok = case check
        when :round then value.match?(/\A\d{1,7}\z/) && Integer(value, 10).between?(1, MAX_ROUND)
        when :criteria_or_rule then value == "criteria" || UUID.match?(value)
        else check.include?(value)
        end
        ok ? nil : "#{value} is not a value #{figure} takes"
      end
    end
  end
end
