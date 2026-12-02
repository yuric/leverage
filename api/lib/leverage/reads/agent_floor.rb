module Leverage
  module Reads
    # The owner's floor, in one read-only snapshot at one database clock.
    class AgentFloor
      STATES = Contract.list("floor_states")
      BLOCKED = Contract.registry.fetch("hold_reasons").select { |row| row.fetch("in_blocked") }.pluck("reason").to_set.freeze
      WORK_STATE = { "provisional" => "starting_a_task", "job" => "doing_a_job", "review" => "reviewing", "task" => "working" }.freeze

      def self.call(workspace_id, since:)
        Snapshot.call(workspace_id) { new(workspace_id, WorkspaceLock.clock).read(since) }
      end

      def initialize(workspace_id, at)
        @workspace_id = workspace_id
        @at = at
      end

      def read(since)
        cards, disabled = read_cards
        cards.sort_by! { |row| [ STATES.index(row[:state]), row[:since].to_s, row[:seat][:name], row[:seat][:id] ] }
        spend, done = Event.where(workspace_id: @workspace_id, at: since..@at, type: %w[cost.reported task.done]).pick(
          Arel.sql("SUM((payload->>'spend')::numeric) FILTER (WHERE type = 'cost.reported')"),
          Arel.sql("COUNT(DISTINCT task_id) FILTER (WHERE type = 'task.done')"))

        { cards: cards, disabled_seats: disabled.map { |seat| { id: seat.id, name: seat.name } },
          counts: cards.pluck(:state).tally.map { |state, count| { state: state, count: count } },
          reported_spend: spend.to_f, done: done, as_of: Shapes.time(@at) }
      end

      def states(seat_ids)
        cards, = read_cards(preview: false, seat_ids: seat_ids)
        cards.to_h { |card| [ card.dig(:seat, :id), card.fetch(:state) ] }
      end

      private

      def read_cards(preview: true, seat_ids: nil)
        scope = Seat.where(workspace_id: @workspace_id, removed_at: nil)
        scope = scope.where(id: seat_ids) if seat_ids
        enabled, disabled = scope.order(:name, :id).partition(&:enabled)
        @seats = enabled.index_by(&:id)
        @credentials = enabled.any?(&:credential_id) ? Credential.where(workspace_id: @workspace_id).order(:position, :id).to_a : []
        @credential_by_id = @credentials.index_by(&:id)
        failed = enabled.select { |seat| seat.run_state == "stopped" && seat.run_stop_reason == "error" }.map(&:id)
        @restart_items = InboxItem.where(workspace_id: @workspace_id, kind: SeatRestarts::ITEM, about_id: failed, state: "open").pluck(:about_id).to_set
        # FR-050 uses the committed run placement, including its account hold
        # until the timer commits. Only the build preview projects lease expiry.
        @awaiting_login = Task.where(workspace_id: @workspace_id, holder_seat_id: failed, state: %w[working finishing],
          id: SeatRuns.credential_holds(@workspace_id).select(:task_id)).pluck(:holder_seat_id).to_set
        work, expired, withdrawn = held_work(enabled.map(&:id))
        offers = if preview
          BuildPreview.new(@workspace_id, @at, enabled, @credentials).call(occupied: work.keys.to_set, expired: expired, withdrawn_checks: withdrawn)
        else
          {}
        end
        @attempts = open_attempts
        project_ids = (@tasks.values + offers.values).filter_map(&:project_id).uniq
        @projects = Project.where(workspace_id: @workspace_id, id: project_ids).pluck(:id, :name).to_h
        load_waits
        cards = enabled.map do |seat|
          held = work.fetch(seat.id, [])
          next card(seat, nil, offers[seat.id]) if held.empty?

          # A seat can keep its old role's job across Change. Compare the
          # states of all its work before choosing what this card names.
          recommendation_items = held.pluck(:recommendation_item_id).compact
          held.map { |piece| card(seat, piece, nil, recommendation_items: recommendation_items) }.min_by do |row|
            piece = row.fetch(:work)
            [ STATES.index(row[:state]), row[:since].to_s, STATES.index(WORK_STATE.fetch(piece[:kind])), piece[:started_at] ]
          end
        end
        [ cards, disabled ]
      end

      def open_attempts
        MentionAttempt.joins("INNER JOIN mentions ON mentions.id = mention_attempts.mention_id AND mentions.workspace_id = mention_attempts.workspace_id")
          .where(workspace_id: @workspace_id, ended_at: nil, mentions: { state: "started", seat_id: @seats.keys })
          .where("mention_attempts.ends_at > ?", @at)
          .select("DISTINCT ON (mentions.seat_id) mention_attempts.*, mentions.seat_id AS recipient_id")
          .order("mentions.seat_id, mention_attempts.opened_at, mention_attempts.id").index_by(&:recipient_id)
      end

      def held_work(seat_ids)
        held = Task.where(workspace_id: @workspace_id).where.not(holder_seat_id: nil).to_a
        expired, current = held.partition { |task| Leases.due?(task, @at) }
        # Disabling a reviewer leaves its pending pass until the lease ends.
        # Its expiry can free a check job held by an enabled General seat.
        due_reviews, reviews = Review.where(workspace_id: @workspace_id, verdict: nil).where.not(reviewer_seat_id: nil)
          .partition { |review| Leases.due?(review, @at) }
        current.select! { |task| @seats.key?(task.holder_seat_id) }
        reviews.select! { |review| @seats.key?(review.reviewer_seat_id) }
        expired_ids = expired.map(&:id)
        pending = PendingTransition.where(workspace_id: @workspace_id, state: "pending", task_id: expired_ids + due_reviews.map(&:task_id))
        withdrawn = RuleCheck.where(workspace_id: @workspace_id, pending_transition_id: pending.select(:id),
          overridden_at: nil, result: [ nil, "error" ]).ids if expired.any? || due_reviews.any?

        jobs = Jobs.live_held_by(@workspace_id, seat_ids, @at)
        if withdrawn.present?
          # Lease expiry cancels the pending submit or verdict, including the
          # live job of each unsettled check. Other jobs of this task survive.
          withdrawn_jobs = RuleCheckAttempt.where(rule_check_id: withdrawn).where.not(job_id: nil).select(:job_id)
          jobs = jobs.where.not(id: withdrawn_jobs)
        end
        @tasks = Task.where(workspace_id: @workspace_id, id: (reviews + jobs).filter_map(&:task_id)).index_by(&:id)
        @tasks.merge!(current.index_by(&:id))
        work = task_work(current)
        starts = latest_events(Event.where(workspace_id: @workspace_id, type: "review.started",
          task_id: reviews.map(&:task_id), subject_id: reviews.map(&:id)), :subject_id)
        reviews.each do |review|
          (work[review.reviewer_seat_id] ||= []) << { kind: "review", task_id: review.task_id,
            started_at: Shapes.time(starts[review.id]&.effective_at || review.created_at) }
        end
        jobs.each do |job|
          (work[job.claimed_by_seat_id] ||= []) << { kind: "job", task_id: job.task_id, job_kind: job.kind,
            started_at: Shapes.time(job.claimed_at), recommendation_item_id: (job.target_id if job.kind == SolutionJobs::KIND) }
        end
        [ work, expired_ids, Array(withdrawn) ]
      end

      def task_work(tasks)
        ids = tasks.map(&:id)
        events = Event.where(workspace_id: @workspace_id, task_id: ids)
        grants = latest_events(events.where("type = ? OR payload->>'lease_seat_id' IS NOT NULL", Leases::BUILDER_GRANT), :task_id)
        announced = latest_events(events.where(type: "criterion.started", actor_kind: "seat")
          .joins("JOIN tasks ON tasks.id = events.task_id AND tasks.round = events.round AND tasks.holder_seat_id = events.actor_id"), :task_id)
        reserved = tasks.filter_map { |task| task.id if task.state == "ready" }
        pending = PendingTransition.where(workspace_id: @workspace_id, task_id: reserved, command: "claim", state: "pending").index_by(&:task_id)
        criteria = Criterion.where(workspace_id: @workspace_id, task_id: ids, kind: "build", removed_at: nil).group_by(&:task_id)
        tasks.to_h do |task|
          if (claim = pending[task.id])
            work = { kind: "provisional", task_id: task.id, started_at: Shapes.time(claim.created_at) }
          else
            rows = criteria.fetch(task.id, [])
            grant = grants[task.id]
            grant = nil if grant && Leases.builder_grantee(grant) != task.holder_seat_id
            announcement = announced[task.id]
            current = rows.find { |row| row.id == announcement.subject_id } if grant && announcement && announcement.seq > grant.seq
            work = { kind: "task", task_id: task.id, started_at: Shapes.time(grant&.effective_at || task.state_changed_at),
              criterion: current&.text, passed: rows.count { |row| row.state == "passed" }, total: rows.size, spent: Shapes.number(task.spent) }
          end
          [ task.holder_seat_id, [ work ] ]
        end
      end

      def latest_events(scope, key)
        scope.select("DISTINCT ON (#{key}) events.*").order(key, seq: :desc).index_by(&key)
      end

      def load_waits
        @holds = Hold.where(workspace_id: @workspace_id, task_id: @tasks.keys, closed_at: nil).order(:opened_at, :id).group_by(&:task_id)
        scope = InboxItem.where(workspace_id: @workspace_id, state: "open")
        rows = scope.where(about_kind: "task", about_id: @tasks.keys)
          .or(scope.where(about_kind: "project", about_id: @tasks.values.filter_map(&:project_id))).order(:opened_at, :id).to_a
        @items = Board.inbox_items(@workspace_id, rows).group_by { |item| [ item[:about_kind], item[:about_id] ] }
        @requirements = BuildPreview::Requirements.new(@workspace_id, @holds.keys) if @holds.any?
      end

      def floor_task(task)
        { id: task.id, title: task.title.to_s, project_id: task.project_id, project_name: @projects[task.project_id] } if task
      end

      def card(seat, work, offer, recommendation_items: [])
        task = @tasks[work[:task_id]] if work
        holds = task && work[:kind] != "job" ? @holds.fetch(task.id, []) : []
        items = if task && %w[task review].include?(work[:kind])
          (@items.fetch([ "task", task.id ], []) + @items.fetch([ "project", task.project_id ], []))
            .reject { |item| recommendation_items.include?(item[:id]) }
            .sort_by { |item| [ item[:opened_at], item[:opened_seq] ] }
        else
          []
        end
        blocked = holds.find { |hold| BLOCKED.include?(hold.reason) }
        limit = holds.first if holds.any? && holds.all? { |hold| hold.reason == "credential_limit" }
        present = RolePresence.polled?(seat, @at) unless seat.credential_id
        restart = SeatRestarts.pending(seat, @at, needs_owner: @restart_items.include?(seat.id)) do
          @credential_by_id.key?(seat.credential_id) && !@awaiting_login.include?(seat.id)
        end
        attempt = @attempts[seat.id]
        reply_started_at = Shapes.time(attempt&.opened_at)
        state, since = if blocked || items.any?
          [ "waiting_on_you", [ Shapes.time(blocked&.opened_at), items.first&.fetch(:opened_at) ].compact.min ]
        elsif limit
          [ "waiting_for_an_account", Shapes.time(limit.opened_at) ]
        elsif seat.paused
          [ "paused", nil ]
        elsif seat.credential_id && seat.run_state != "running"
          [ "stopped", nil ]
        elsif !seat.credential_id && !seat.last_polled_at
          [ "not_connected_yet", nil ]
        elsif !seat.credential_id && !present
          [ "not_connected", Shapes.time(seat.last_polled_at + RolePresence::OFFLINE_AFTER) ]
        elsif work
          [ WORK_STATE.fetch(work[:kind]), work[:started_at] ]
        elsif attempt
          [ "replying_in_chat", reply_started_at ]
        else
          [ "idle", nil ]
        end
        account = waiting_account(task, limit) if limit
        { seat: Shapes.seat(seat, present: present, restart_pending: restart), state: state, since: since,
          work: work&.except(:task_id, :recommendation_item_id)&.merge(task: floor_task(task)), next_build_task: floor_task(offer),
          open_mention_attempt_id: attempt&.id, reply_started_at: reply_started_at, waiting_for_credential_id: account&.id,
          credential_name: account&.name, reset_at: (Shapes.time(account.limited_until) if account&.state == "active"),
          wait_reason: blocked&.reason, oldest_item: items.first, more_items: [ items.size - 1, 0 ].max }
      end

      def waiting_account(task, hold)
        holder = @seats[task.holder_seat_id]
        candidates = Candidates.for(holder, credentials: @credentials)
          .select { |credential| Candidates.passes_for_work?(holder, credential, task, requirements: @requirements) }
        limited = candidates.select { |credential| credential.state == "active" && credential.limited?(@at) }
        limited.select(&:limited_until).min_by { |credential| [ credential.limited_until, credential.position ] } ||
          candidates.find { |credential| credential.state == "signed_out" } || limited.first || @credential_by_id[hold.credential_id]
      end
    end
  end
end
