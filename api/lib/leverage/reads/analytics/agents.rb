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

        # The tasks each seat built and the reviews it ended come from
        # Reviews, which runs first and keeps them in query.memo.
        def call(query, time)
          rows = query.rows(<<~SQL)
            WITH #{Interruptions.starts_cte(query)}
            SELECT 'interruptions' AS what, seat_id, count(*) AS n FROM starts WHERE COALESCE(seat_id, '') <> '' GROUP BY seat_id
            UNION ALL
            SELECT 'restarts', payload->>'seat_id', count(*) FROM events
              WHERE workspace_id = :w AND type = 'seat.run_restart_queued' AND effective_at >= #{query.ps}
                AND #{query.only_all_projects}
              GROUP BY payload->>'seat_id'
          SQL
          counts = Hash.new { |hash, seat| hash[seat] = {} }
          query.memo.fetch(:built_by_seat).each { |seat, row| counts[seat]["built"] = row.slice("first").merge("n" => row.fetch("tasks")) }
          query.memo.fetch(:reviews_by_seat).each { |seat, n| counts[seat]["reviews"] = { "n" => n } }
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
