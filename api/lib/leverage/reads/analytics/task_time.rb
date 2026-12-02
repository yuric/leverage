module Leverage
  module Reads
    module Analytics
      # The three sections read from task_steps (FR-158, FR-159, FR-160),
      # each seat's working time for By agent (FR-165), and the wait_owner
      # and wait_review time each rule caused for Rule checks (FR-162), from
      # one statement: the steps in the period summed by everything a figure
      # splits them by (a few hundred groups at most), and the top criteria.
      # The figures are those sums added up here, exactly, in microseconds.
      #
      # A step counts for its part inside the period, an open one to as_of
      # (TaskTimeline's arithmetic). The part of a task's steps in its Time in
      # Ideas is apart: Where the time went lists it under ideas and leaves
      # it out of the total, and the other figures read only the part after
      # it, so for one task over All time the total equals its time to Done.
      # A rule's held-up steps count both parts, as RuleTiming counts the
      # whole step.
      class TaskTime
        WAIT_ONE_LINE = { "wait_seat" => :seat_seconds, "wait_builder" => :builder_seconds,
                          "wait_contract" => :contract_seconds }.freeze
        TOP = 20

        # One group of steps, its microseconds as exact seconds.
        Group = Data.define(:kind, :step_class, :seat_id, :on_criterion, :cause_kind, :cause_rule_id, :rework_round,
          :owner_reason, :check_rule, :limit_credential, :work, :ideas)

        def initialize(query)
          @query = query
          rows = query.rows(<<~SQL, top: TOP)
            WITH #{query.tasks_cte}, #{query.steps_cte.sub("psteps AS (", "psteps AS MATERIALIZED (")}
            SELECT 'group' AS what, s.kind, s.step_class, s.seat_id,
              CASE WHEN s.kind = 'build' THEN s.subject_kind IS NOT DISTINCT FROM 'criterion' END AS on_criterion,
              s.cause_kind, s.cause_rule_id, CASE WHEN s.kind = 'rework' THEN s.round END AS rework_round,
              h.reason AS owner_reason,
              CASE WHEN h.reason IN (#{query.quote_list(RuleChecks::CHECK_HOLDS)}) THEN COALESCE(h.rule_id, rc.rule_id) END
                AS check_rule,
              CASE WHEN s.kind = 'wait_limit' THEN s.subject_id END AS limit_credential,
              NULL::uuid AS criterion_id, NULL::uuid AS task_id, sum(s.work_us) AS work_us, sum(s.ideas_us) AS ideas_us
            FROM psteps s
            LEFT JOIN holds h ON s.kind = 'wait_owner' AND s.subject_kind = 'hold' AND h.id = s.subject_id
            LEFT JOIN rule_checks rc ON rc.id = h.rule_check_id
            GROUP BY 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
            UNION ALL
            (SELECT 'top', NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, s.subject_id, s.task_id,
              sum(s.work_us), 0 FROM psteps s
              WHERE s.kind = 'build' AND s.subject_kind = 'criterion'
              GROUP BY s.subject_id, s.task_id HAVING sum(s.work_us) > 0
              ORDER BY sum(s.work_us) DESC, s.subject_id LIMIT :top)
          SQL
          tops, groups = rows.partition { |row| row.fetch("what") == "top" }
          @tops = tops
          @groups = groups.map do |row|
            Group.new(kind: row["kind"], step_class: row["step_class"], seat_id: row["seat_id"],
              on_criterion: row["on_criterion"], cause_kind: row["cause_kind"], cause_rule_id: row["cause_rule_id"],
              rework_round: row["rework_round"]&.to_i, owner_reason: row["owner_reason"], check_rule: row["check_rule"],
              limit_credential: row["limit_credential"], work: Numbers.seconds_of_micros(row["work_us"]),
              ideas: Numbers.seconds_of_micros(row["ideas_us"]))
          end
        end

        def time
          kinds = sums(@groups, &:kind)
          ideas = sums(@groups, :ideas, &:kind)
          total = kinds.values.sum(0r)
          ideas_total = ideas.values.sum(0r)
          classes = Contract.registry.fetch("lists").fetch("step_classes").map do |step_class|
            seconds = @groups.select { |group| group.step_class == step_class }.sum(0r, &:work)
            { step_class: step_class, seconds: Numbers.number(seconds), share: Numbers.share(seconds, total) }
          end
          { not_recorded_before: steps_start, total_seconds: Numbers.number(total), by_class: classes,
            by_kind: by_kind(kinds, total), ideas_seconds: Numbers.number(ideas_total), ideas_by_kind: by_kind(ideas, ideas_total) }
        end

        def waiting
          owner = sums(of_kind("wait_owner").select(&:owner_reason), &:owner_reason)
          limits = sums(of_kind("wait_limit").select(&:limit_credential), &:limit_credential)
          reviews = sums(of_kind("wait_review"), &:cause_rule_id)
          credentials = @query.names.credentials(limits.keys)
          rules = @query.names.rules(reviews.keys.compact)
          { not_recorded_before: steps_start,
            owner: positive(owner).map { |reason, seconds| { reason: reason, seconds: Numbers.number(seconds) } },
            limit: positive(limits).map { |id, seconds| { credential: credentials.call(id), seconds: Numbers.number(seconds) } },
            ready_credential_limit_seconds: ready_credential_limit_seconds,
            ready_other_seconds: Numbers.number(of_kind("wait_ready").reject { |group| group.cause_kind == "credential_limit" }.sum(0r, &:work)),
            review: positive(reviews).map { |id, seconds| { rule: (rules.call(id) if id), seconds: Numbers.number(seconds) } },
            **WAIT_ONE_LINE.to_h { |kind, field| [ field, kind_seconds(kind) ] },
            needs_you: NeedsYou.call(@query), questions: NeedsYou.questions(@query) }
        end

        def criteria
          builds = of_kind("build")
          seated = builds.select(&:seat_id)
          seats = @query.names.seats(seated.map(&:seat_id))
          by_seat = seated.group_by(&:seat_id).map do |seat_id, groups|
            { seat: seats.call(seat_id), on_criterion_seconds: Numbers.number(build_sum(groups, true)),
              unattributed_seconds: Numbers.number(build_sum(groups, false)) }
          end
          { not_recorded_before: steps_start, on_criterion_seconds: Numbers.number(build_sum(builds, true)),
            unattributed_seconds: Numbers.number(build_sum(builds, false)), by_seat: by_seat,
            wait_review_seconds: kind_seconds("wait_review"), review_seconds: kind_seconds("review"),
            rework_by_round: positive(sums(of_kind("rework"), &:rework_round)).sort_by(&:first)
              .map { |round, seconds| { round: round, seconds: Numbers.number(seconds) } },
            top_criteria: top_criteria }
        end

        # seat id => [working seconds, on-criterion build, all build] for By agent.
        def by_seat
          seats = Hash.new { |hash, key| hash[key] = [ 0r, 0r, 0r ] }
          @groups.each do |group|
            next unless group.seat_id

            seats[group.seat_id][0] += group.work if group.step_class == "working"
            next unless group.kind == "build"

            seats[group.seat_id][1] += group.work if group.on_criterion
            seats[group.seat_id][2] += group.work
          end
          seats
        end

        # rule id => [wait_owner seconds under the holds its failed or
        # errored checks opened, wait_review seconds naming it], both parts
        # of each step (Rule checks, FR-162).
        def rule_waits
          waits = Hash.new { |hash, key| hash[key] = [ 0r, 0r ] }
          @groups.each do |group|
            waits[group.check_rule][0] += group.work + group.ideas if group.check_rule && group.kind == "wait_owner"
            waits[group.cause_rule_id][1] += group.work + group.ideas if group.cause_rule_id && group.kind == "wait_review"
          end
          waits
        end

        # The seconds of one kind's steps after Time in Ideas, in the period.
        def kind_seconds(kind) = Numbers.number(of_kind(kind).sum(0r, &:work))

        def ready_credential_limit_seconds
          Numbers.number(of_kind("wait_ready").select { |group| group.cause_kind == "credential_limit" }.sum(0r, &:work))
        end

        private

        def steps_start = (@steps_start ||= [ @query.first_row_after_start("task_steps", "opened_at") ]).first

        def of_kind(kind) = @groups.select { |group| group.kind == kind }

        # key => seconds of the groups, by the block's key; column :work or :ideas.
        def sums(groups, column = :work)
          groups.each_with_object(Hash.new(0r)) { |group, sums| sums[yield(group)] += group.public_send(column) }
        end

        def positive(sums) = sums.select { |_key, seconds| seconds.positive? }

        def build_sum(groups, on_criterion) = groups.select { |group| !!group.on_criterion == on_criterion }.sum(0r, &:work)

        def by_kind(sums, total)
          classes = @groups.to_h { |group| [ group.kind, group.step_class ] }
          positive(sums).sort_by { |kind, seconds| [ -seconds, STEP_KINDS.index(kind) ] }.map do |kind, seconds|
            { step_kind: kind, step_class: classes.fetch(kind), seconds: Numbers.number(seconds), share: Numbers.share(seconds, total) }
          end
        end

        # The criteria with the most build time in the period, at most 20,
        # each with its task's title and its text.
        def top_criteria
          tasks = @query.names.tasks(@tops.map { |row| row.fetch("task_id") })
          texts = Criterion.where(workspace_id: @query.workspace_id, id: @tops.map { |row| row.fetch("criterion_id") }).pluck(:id, :text).to_h
          @tops.map do |row|
            task = tasks.call(row.fetch("task_id"))
            text = texts[row.fetch("criterion_id")].presence unless task.fetch(:content_deleted)
            { criterion_id: row.fetch("criterion_id"), task: task, text: text,
              seconds: Numbers.number(Numbers.seconds_of_micros(row.fetch("work_us"))) }
          end.sort_by { |entry| [ -entry.fetch(:seconds), entry.fetch(:criterion_id) ] }
        end
      end
    end
  end
end
