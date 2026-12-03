module Leverage
  module Reads
    module Analytics
      # Spend (FR-164): the tokens and reported spend of the cost.reported
      # events of the period, under the project of each report (the one
      # whose budget counted it). A run on a login reports tokens and a
      # spend of 0; nothing is estimated.
      #
      # The work a report paid for is its subject (WORK_OF_SUBJECT): none
      # for building, a review, a job by its kind, or a mention attempt for
      # replying in chat. A job's spend counts on its project and on no
      # task, as Costs counts it.
      #
      # A report's credential is the one last recorded for its work before
      # it (docs/analytics/PRD.md, Decisions 4): task.claimed for building
      # (that task and seat), review.started for a review, job.claimed for a
      # job, or a later credential.switched naming that work, whose subject
      # took over. For a reply in chat, mention.started marks each attempt
      # with its own captured credential. A work stream's events are put in
      # seq order and each report takes the credential of the last recording
      # event before it, in one pass of window functions. A null credential
      # marks an agent that connects on its own. A credential whose row is
      # gone is a removed one.
      #
      # Budgets and tasks at their cap are totals for all time.
      module Spend
        TOP = 20
        CREDENTIAL_EVENTS = %w[task.claimed review.started job.claimed mention.started credential.switched].freeze
        # A work stream's kind, as a number: a sort key with no collation.
        BUILDING = 1
        REVIEW = 2
        JOB = 3
        MENTION = 4
        # cost.reported's subject kind => the work it paid for; :job is the
        # job's kind. A test holds it to the registry's subject kinds.
        WORK_OF_SUBJECT = { nil => "building", "review" => "reviewing", "job" => :job, "mention_attempt" => "replying" }.freeze

        module_function

        # reports: the cost.reported events of the period under the filter,
        # each with its tokens, spend, work and the credential recorded for
        # it (cred: an id as text, or 'none').
        #
        # A report outside the period or the filter records nothing, so it
        # is left out before the work streams are sorted; and a recording
        # event carries only what the sort needs, its report columns null.
        def reports_cte(query)
          types = query.quote_list(CREDENTIAL_EVENTS + %w[cost.reported])
          report = "e.type = 'cost.reported'"
          only_report = ->(column) { "CASE WHEN #{report} THEN #{column} END" }
          <<~SQL
            work_events AS (
              SELECT e.seq, e.type,
                #{%w[id task_id project_id subject_kind subject_id actor_kind actor_id effective_at]
                  .map { |column| "#{only_report.call("e.#{column}")} AS #{column}" }.join(", ")},
                #{only_report.call("COALESCE((e.payload->>'tokens')::numeric, 0)")} AS tokens,
                #{only_report.call("COALESCE((e.payload->>'spend')::numeric, 0)")} AS spend,
                w.work_kind, w.work_id, w.work_seat,
                CASE
                  WHEN #{report} THEN NULL
                  WHEN e.type = 'credential.switched' THEN COALESCE(e.subject_id::text, 'none')
                  ELSE COALESCE(e.payload->>'credential_id', 'none')
                END AS marker
              FROM events e
              CROSS JOIN LATERAL (
                SELECT CASE
                    WHEN e.type = 'task.claimed' THEN #{BUILDING}
                    WHEN e.type = 'review.started' THEN #{REVIEW}
                    WHEN e.type = 'job.claimed' THEN #{JOB}
                    WHEN e.type = 'mention.started' THEN #{MENTION}
                    WHEN e.type = 'credential.switched' THEN CASE
                      WHEN e.payload->>'job_id' IS NOT NULL THEN #{JOB} WHEN e.payload->>'review_id' IS NOT NULL THEN #{REVIEW}
                      WHEN e.payload->>'mention_attempt_id' IS NOT NULL THEN #{MENTION}
                      ELSE #{BUILDING} END
                    WHEN e.subject_kind = 'job' THEN #{JOB} WHEN e.subject_kind = 'review' THEN #{REVIEW}
                    WHEN e.subject_kind = 'mention_attempt' THEN #{MENTION}
                    WHEN e.subject_kind IS NULL THEN #{BUILDING}
                  END AS work_kind,
                  CASE
                    WHEN e.type IN ('task.claimed', 'cost.reported') AND e.subject_kind IS NULL THEN e.task_id
                    WHEN e.type IN ('review.started', 'job.claimed', 'cost.reported') THEN e.subject_id
                    WHEN e.type = 'mention.started' THEN CAST(e.payload->>'attempt_id' AS uuid)
                    WHEN e.payload->>'job_id' IS NOT NULL THEN CAST(e.payload->>'job_id' AS uuid)
                    WHEN e.payload->>'review_id' IS NOT NULL THEN CAST(e.payload->>'review_id' AS uuid)
                    WHEN e.payload->>'mention_attempt_id' IS NOT NULL THEN CAST(e.payload->>'mention_attempt_id' AS uuid)
                    ELSE e.task_id
                  END AS work_id,
                  CASE
                    WHEN e.type = 'task.claimed' THEN COALESCE(CAST(e.payload->>'seat_id' AS uuid), e.actor_id)
                    WHEN e.type = 'cost.reported' AND e.subject_kind IS NULL THEN e.actor_id
                    WHEN e.type = 'credential.switched' AND e.payload->>'job_id' IS NULL AND e.payload->>'review_id' IS NULL
                      AND e.payload->>'mention_attempt_id' IS NULL THEN CAST(e.payload->>'seat_id' AS uuid)
                  END AS work_seat
              ) w
              WHERE e.workspace_id = :w AND e.type IN (#{types})
                AND (NOT #{report} OR (e.effective_at >= #{query.ps} AND #{query.project_condition("e.project_id")}))
            ),
            carried AS (
              SELECT w.*, max(CASE WHEN marker IS NOT NULL THEN seq END)
                OVER (PARTITION BY work_kind, work_id, work_seat ORDER BY seq) AS recorded_seq
              FROM work_events w
            ),
            reports AS MATERIALIZED (
              SELECT c.id, c.task_id, c.project_id, c.subject_kind, c.actor_kind, c.actor_id, c.effective_at,
                c.tokens, c.spend,
                COALESCE(r.marker, 'none') AS cred,
                #{work_case} AS work
              FROM carried c
              LEFT JOIN work_events r ON r.seq = c.recorded_seq
              LEFT JOIN jobs j ON c.subject_kind = 'job' AND j.id = c.subject_id
              WHERE c.type = 'cost.reported'
            )
          SQL
        end

        # The SQL CASE of WORK_OF_SUBJECT over the report c and its job j.
        def work_case
          arms = WORK_OF_SUBJECT.map do |subject, work|
            condition = subject.nil? ? "c.subject_kind IS NULL" : "c.subject_kind = '#{subject}'"
            "WHEN #{condition} THEN #{work == :job ? "j.kind" : "'#{work}'"}"
          end
          "CASE #{arms.join(" ")} END"
        end

        def call(query)
          rows = query.rows(<<~SQL, top: TOP)
            WITH #{reports_cte(query)}
            SELECT 'total' AS what, NULL AS k1, sum(tokens) AS tokens, sum(spend) AS spend FROM reports
            UNION ALL
            SELECT 'project', project_id::text, sum(tokens), sum(spend) FROM reports GROUP BY project_id
            UNION ALL
            SELECT 'work', work, sum(tokens), sum(spend) FROM reports WHERE work IS NOT NULL GROUP BY work
            UNION ALL
            SELECT 'credential', cred, sum(tokens), sum(spend) FROM reports GROUP BY cred
            UNION ALL
            SELECT 'seat', actor_id::text, sum(tokens), sum(spend) FROM reports WHERE actor_kind = 'seat' GROUP BY actor_id
            UNION ALL
            SELECT 'bucket', to_char(#{query.bucket_of("effective_at")}, 'YYYY-MM-DD'), sum(tokens), sum(spend)
              FROM reports GROUP BY 2
            UNION ALL
            (SELECT 'task', task_id::text, sum(tokens), sum(spend) FROM reports
              WHERE task_id IS NOT NULL AND subject_kind IS DISTINCT FROM 'job'
              GROUP BY task_id ORDER BY sum(spend) DESC, sum(tokens) DESC, task_id LIMIT :top)
          SQL
          by = rows.group_by { |row| row.fetch("what") }
          total = by.fetch("total").first
          projects = query.names.projects(by.fetch("project", []).filter_map { |row| row.fetch("k1") })
          credentials = query.names.credentials(by.fetch("credential", []).map { |row| credential_id(row.fetch("k1")) })
          tasks = query.names.tasks(by.fetch("task", []).map { |row| row.fetch("k1") })
          # By agent reads the reports each seat wrote (FR-165).
          query.memo[:spend_by_seat] = by.fetch("seat", []).to_h { |row| [ row.fetch("k1"), amounts(row) ] }
          { not_recorded_before: query.first_event_after_start(%w[cost.reported]), **amounts(total),
            buckets: buckets(query, by.fetch("bucket", []).index_by { |row| row.fetch("k1") }),
            by_project: sorted(by.fetch("project", [])).map { |row| { project: projects.call(row.fetch("k1")), **amounts(row) } },
            top_tasks: sorted(by.fetch("task", [])).map { |row| { task: tasks.call(row.fetch("k1")), **amounts(row) } },
            by_work: sorted(by.fetch("work", [])).map { |row| { work: row.fetch("k1"), **amounts(row) } },
            by_credential: sorted(by.fetch("credential", [])).map do |row|
              { credential: credentials.call(credential_id(row.fetch("k1"))), **amounts(row) }
            end,
            budgets: budgets(query), over_cap: over_cap(query) }
        end

        def credential_id(cred) = cred == "none" ? nil : cred

        def amounts(row) = { tokens: Numbers.integer(row["tokens"]&.to_i), spend: Numbers.number(row["spend"] || 0) }

        def sorted(rows) = rows.sort_by { |row| [ -row.fetch("spend").to_r, -row.fetch("tokens").to_r, row.fetch("k1").to_s ] }

        # Every day or week of the chart, with the sums of those that had
        # reports (start => row).
        def buckets(query, sums)
          query.rows("WITH #{query.buckets_cte} SELECT start FROM buckets ORDER BY local_start").map do |row|
            { start: row.fetch("start"), **amounts(sums.fetch(row.fetch("start"), {})) }
          end
        end

        # Each project's budget against its spend, for all time.
        def budgets(query)
          return [] if query.project_scope == "none"

          scope = Project.where(workspace_id: query.workspace_id).order(:created_at, :id)
          scope = scope.where(id: query.project_id) if query.project_scope == "one"
          projects = query.names.projects(scope.pluck(:id))
          scope.pluck(:id, :budget, :spent).map do |id, budget, spent|
            { project: projects.call(id), budget: Numbers.number(budget), spent: Numbers.number(spent) }
          end
        end

        # Tasks whose spend has reached their cap, for all time.
        def over_cap(query)
          Numbers.integer(query.one(<<~SQL).fetch("n"))
            SELECT count(*) AS n FROM tasks t
            WHERE t.workspace_id = :w AND #{query.project_condition("t.project_id")}
              AND t.budget_cap IS NOT NULL AND t.spent >= t.budget_cap
          SQL
        end
      end
    end
  end
end
