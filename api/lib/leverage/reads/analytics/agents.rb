module Leverage
  module Reads
    module Analytics
      # By agent (FR-165): one row per seat with a figure in the period, a
      # removed one marked removed. Its working time is the working steps
      # naming it (TaskTime); the tasks it built that reached Done are the
      # tasks Done in the period whose last task.submitted it wrote, and
      # their share Done at the first review; the reviews it ended are the
      # verdicts of the period whose review names it as reviewer; its share
      # of build time on a criterion is FR-160's; its tokens and spend are
      # the cost.reported events it wrote (Spend); its interruptions are
      # those of the period naming it, and its restarts its
      # seat.run_restart_queued events (All projects only).
      module Agents
        module_function

        def call(query, time)
          rows = query.rows(<<~SQL)
            WITH #{query.tasks_cte}, #{Reviews.done_cte(query)}, #{Reviews.verdicts_cte(query)},
            #{Interruptions.starts_cte(query)},
            builders AS (
              SELECT d.task_id, b.actor_id AS seat_id FROM done d
              JOIN LATERAL (
                SELECT s.actor_id FROM events s WHERE s.workspace_id = :w AND s.task_id = d.task_id
                  AND s.type = 'task.submitted' AND s.actor_kind = 'seat' ORDER BY s.seq DESC LIMIT 1
              ) b ON TRUE
            )
            SELECT 'built' AS what, seat_id::text AS seat_id, count(*) AS n,
              count(*) FILTER (WHERE #{Reviews.first_review_condition("builders.task_id")}) AS first
              FROM builders GROUP BY seat_id
            UNION ALL
            SELECT 'reviews', reviewer_seat_id::text, count(*), 0 FROM verdicts
              WHERE reviewer_seat_id IS NOT NULL GROUP BY reviewer_seat_id
            UNION ALL
            SELECT 'interruptions', seat_id, count(*), 0 FROM starts WHERE COALESCE(seat_id, '') <> '' GROUP BY seat_id
            UNION ALL
            SELECT 'restarts', payload->>'seat_id', count(*), 0 FROM events
              WHERE workspace_id = :w AND type = 'seat.run_restart_queued' AND effective_at >= #{query.ps}
                AND #{query.only_all_projects}
              GROUP BY payload->>'seat_id'
          SQL
          counts = Hash.new { |hash, seat| hash[seat] = {} }
          rows.each { |row| counts[row.fetch("seat_id")][row.fetch("what")] = row if row.fetch("seat_id") }
          steps = time.by_seat
          spend = query.memo.fetch(:spend_by_seat) { {} }
          ids = (counts.keys + steps.keys + spend.keys).uniq
          seats = query.names.seats(ids)
          ids.map { |id| row(seats.call(id), counts[id], steps.fetch(id, [ 0r, 0r, 0r ]), spend.fetch(id, nil)) }
            .reject { |row| empty?(row) }
            .sort_by { |row| [ -row.fetch(:working_seconds), row.dig(:seat, :name).to_s, row.dig(:seat, :seat_id) ] }
            .then { |list| { seats: list } }
        end

        def row(seat, counts, steps, spend)
          working, on_criterion, build = steps
          count = ->(what, column = "n") { Numbers.integer(counts.dig(what, column)) }
          built = count.call("built")
          { seat: seat, working_seconds: Numbers.number(working), built_done: built,
            reviews_ended: count.call("reviews"), first_review_share: Numbers.share(count.call("built", "first"), built),
            on_criterion_share: Numbers.share(on_criterion, build), tokens: spend ? spend.fetch(:tokens) : 0,
            spend: spend ? spend.fetch(:spend) : 0.0, interruptions: count.call("interruptions"),
            restarts: count.call("restarts") }
        end

        def empty?(row)
          row.fetch(:working_seconds).zero? && %i[built_done reviews_ended tokens interruptions restarts].all? { |key| row.fetch(key).zero? } &&
            row.fetch(:spend).zero?
        end
      end
    end
  end
end
