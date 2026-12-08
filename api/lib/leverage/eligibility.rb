module Leverage
  # Who may act on what (PRD L456, L544-L548; milestone 2 plan EN-8, EN-15,
  # EN-23; RC-50; milestone 3 plan HD-4, HE-14; milestone 4 plan RD-12,
  # RD-14, RD-50, RD-51): whether a seat may claim, the next task and the
  # next review a seat gets with the reviews claim-next skips, whether a
  # reviewer may take a review, whether a failed review's builder is free,
  # and the refusals that say a seat may not act on a task or a review. It
  # reads and writes nothing else; the claims call it under the workspace
  # lock with the command's time, so what it picks is what they take, and
  # GET /v1/next calls it outside one, at the time it reads.
  #
  # A seat the app runs claims only where its run is placed (HD-4): one of
  # its candidates is available for the work (Candidates, rules 1 to 3) and
  # its run is on the first of them (seats.run_credential_id, HD-3), so
  # every claim records the account that does the work (L667, L690). A seat
  # that connects on its own has no candidates and no run the app places.
  module Eligibility
    PRIORITY_ORDER = Arel.sql("CASE tasks.priority WHEN 'high' THEN 0 WHEN 'normal' THEN 1 ELSE 2 END")
    CLAIM_HOOK = "task.before_claim".freeze

    # What may_review? reads about a review whatever the seat, read once
    # when first asked and then kept: the seats that built the task (L455,
    # task.claimed), the provider rule's answer for each provider
    # (Gating.provider_allowed?, which depends on the provider alone), and,
    # for the seats the app runs, the review's task and the workspace's
    # credentials, from which Candidates judges each seat's candidates.
    # "No reviewer is eligible" asks may_review? of every connected
    # reviewer under the workspace lock, so one ReviewFacts serves them all
    # (issue #369). It holds what it read: build a new one for each
    # command.
    class ReviewFacts
      def initialize(review, ignore_provider_rule: false, builders: nil, unjudgeable_seats: nil, task: nil, credentials: nil)
        @review = review
        @ignore_provider_rule = ignore_provider_rule
        @allowed = {}
        @builders = builders
        @unjudgeable_seats = unjudgeable_seats
        @task = task
        @credentials = credentials
      end

      # A copy that treats different_provider_review as off while reusing
      # everything already loaded, so ReviewerEligibility can check whether
      # turning the provider rule off would make any seat eligible without
      # extra database reads.
      def without_provider_rule
        self.class.new(@review, ignore_provider_rule: true, builders: @builders,
          unjudgeable_seats: @unjudgeable_seats, task: @task, credentials: @credentials)
      end

      # Whether the seat was ever given a builder lease on the review's
      # task: Eligibility.built_by(seat) for the task, from the same grants.
      def built_by?(seat)
        @builders ||= Eligibility.builder_grants(@review.workspace_id).where(task_id: @review.task_id)
          .pluck(Arel.sql("payload ->> 'seat_id'")).to_set
        seat.workspace_id == @review.workspace_id && @builders.include?(seat.id)
      end

      # FR-208: whether the judging rules let the seat judge the review's
      # task. Reads the unjudgeable seats once per review, so the reviewers'
      # count adds no statement under the workspace lock (issue #369).
      def may_judge?(seat)
        return false if AgentManagement.added?(seat)

        @unjudgeable_seats ||= AgentManagement.unjudgeable_seat_ids(@review.workspace_id, @review.task_id)
        !@unjudgeable_seats.include?(seat.id)
      end

      def provider_allowed?(provider)
        return true if @ignore_provider_rule

        @allowed.fetch(provider) do
          @allowed[provider] = Gating.provider_allowed?(task_id: @review.task_id, provider: provider)
        end
      end

      # The review's task, what rule 3 reads its minimum strength rank from.
      def task
        @task ||= Task.find(@review.task_id)
      end

      # The credentials Candidates.for reads the seat's candidates from:
      # the review's workspace's, in position order, read once; nil, so
      # that Candidates reads them itself, for a seat of another workspace.
      def credentials_for(seat)
        return unless seat.workspace_id == @review.workspace_id

        @credentials ||= Credential.where(workspace_id: @review.workspace_id).order(:position, :id).to_a
      end
    end

    # What builder_free? reads about builders, read once for many builders
    # and the tasks they are asked about: Finishing.after_command asks
    # whether each waiting Finishing task's builder is free after almost
    # every command, heartbeats and the sweep's timers included, under the
    # workspace lock, and while the builders are busy it asks of every
    # waiting task (finding SP-2). The tasks and open reviews naming the
    # seats, the live jobs of the General ones among them, the workspace's
    # credentials and the tasks' harness needs are each read once, when
    # first needed. It holds what it read and what held! tells it: build a
    # new one for each command.
    class BuilderFacts
      # seats: - the builders asked about; tasks: - every task free? is
      #        asked about, whose harness needs rule 3 reads.
      def initialize(workspace_id, seats, tasks, at:)
        @workspace_id = workspace_id
        @seats = seats
        @tasks = tasks
        @at = at
      end

      # Eligibility.builder_free?(seat, task, at: at), from the reads.
      def free?(seat, task)
        return false unless seat&.enabled && !seat.paused && seat.removed_at.nil?
        return false if busy.include?(seat.id)

        seat.credential_id.nil? ||
          !Candidates.first_available(seat, task, @at, credentials: credentials, requirements: requirements).nil?
      end

      # The seat was just given a task to hold: it is busy from now on.
      def held!(seat)
        busy << seat.id
      end

      private

      # holds_rows? or holds_anything? for every seat: a task or an open
      # review naming it, whatever its lease's due time, or, for a General
      # seat, a claimed job whose run is live (Jobs.held).
      def busy
        @busy ||= begin
          ids = @seats.map(&:id)
          general = @seats.select { |seat| seat.role == "general" }.map(&:id)
          seats = Task.where(workspace_id: @workspace_id, holder_seat_id: ids).distinct.pluck(:holder_seat_id).to_set
          seats.merge(Review.where(workspace_id: @workspace_id, reviewer_seat_id: ids, verdict: nil).distinct.pluck(:reviewer_seat_id))
          seats.merge(Jobs.live_held_by(@workspace_id, general, @at).pluck(:claimed_by_seat_id)) if general.any?
          seats
        end
      end

      def credentials
        @credentials ||= Credential.where(workspace_id: @workspace_id).order(:position, :id).to_a
      end

      def requirements
        @requirements ||= BuildPreview::Requirements.new(@workspace_id, @tasks.map(&:id))
      end
    end

    module_function

    # Whether the seat may claim at all (L545): enabled, not paused, not
    # removed, of the role that claims this kind (a builder a task, a
    # reviewer a review), holding no task or review, with no approved
    # action waiting for it, and, for a seat the app runs, its run on its
    # first available candidate (HD-4).
    #
    # kind - :task or :review.
    def may_claim?(seat, kind, at: Time.current, task: nil)
      return false unless seat && seat.enabled && !seat.paused && seat.removed_at.nil?
      return false unless kind == :review ? Permissions.works?(seat) : Permissions.builds?(seat)
      return false unless Roles.acts_as?(seat.role, kind == :review ? "reviewer" : "builder")
      # FR-208: an agent a seat added only builds.
      return false if kind == :review && AgentManagement.added?(seat)
      return claim_standing?(seat, task) && momentary?(seat, task, at: at) if task
      return false unless idle_for_claim?(seat, at: at)

      placed_for?(seat, nil, at)
    end

    # Whether the seat is idle enough to take a new claim.
    def idle_for_claim?(seat, at: Time.current)
      !holds_anything?(seat, at: at) && Finishing.waiting_for(seat).empty?
    end

    # Escalation reads standing even when the seat is paused or has work.
    def standing?(seat, task, rank:)
      builder_at_rank?(seat, rank) && !reviewed?(seat, task)
    end

    # FR-133 excludes a General seat that reviewed, even when it would
    # qualify by the ordinary claim fallback.
    def delegate_standing?(seat, task)
      builder_at_rank?(seat, task.minimum_strength_rank) && (seat.role != "general" || !reviewed?(seat, task))
    end

    # A claim also needs the seat and the task to be free now. The gating
    # filter includes projects that reached their budget while the rule is on.
    def momentary?(seat, task, at:, excluded_task_ids: nil, check_give_back: true)
      return false unless Permissions.builds?(seat)
      return false if seat.paused || !idle_for_claim?(seat, at: at)
      return false if task.holder_seat_id || on_hold?(task) || PendingTransitions.of(task)
      return false if TaskTags.waiting?(task) # FR-223
      return false if task.project_id && Project.exists?(id: task.project_id, paused: true)
      excluded_task_ids ||= excluded_builds(seat)
      return false if excluded_task_ids.include?(task.id)
      return false if check_give_back && give_back?(seat, task)

      placed_for?(seat, task, at)
    end

    def claim_standing?(seat, task, builders: nil, reviewed: nil)
      rank = task.minimum_strength_rank
      return false unless Delegations.admits?(task, seat) && builder_at_rank?(seat, rank)
      reviewed ||= ->(builder, work) { reviewed?(builder, work) }
      return true unless seat.role == "general" && reviewed.call(seat, task)

      builders ||= Seat.where(workspace_id: task.workspace_id, role: Roles.roles_acting_as("builder"), enabled: true,
        removed_at: nil, paused: false)
      builders.none? do |other|
        other.id != seat.id && !other.paused && builder_at_rank?(other, rank) && !reviewed.call(other, task)
      end
    end

    def builder_at_rank?(seat, rank)
      seat&.enabled && Permissions.builds?(seat) && seat.removed_at.nil? && Roles.acts_as?(seat.role, "builder") &&
        (!rank || seat.strength_rank >= rank)
    end

    def reviewed?(seat, task)
      Event.exists?(workspace_id: task.workspace_id, task_id: task.id, type: "review.started",
        actor_kind: "seat", actor_id: seat.id)
    end

    # The Ready task the seat would claim now, or nil: by priority high,
    # normal, low, then the oldest, then the id (EN-23); with no open hold,
    # no minimum strength rank above the seat's, a running project, and not
    # filtered out by gating (RC-19); and, for a seat the app runs, a task
    # it is placed for (HD-4). nil too when the seat may not claim.
    #
    # Before that order comes a task on which the seat has a failed claim
    # check the owner overrode, on the task's current inputs (milestone 4
    # plan RD-14), so the override does what L910 says: the task proceeds
    # on the seat's next request.
    def next_task(seat, at: Time.current)
      task_and_skipped(seat, at: at).first
    end

    def excluded_builds(seat)
      Gating.claimable_filter(seat_id: seat.id, kind: :task).excluded_task_ids.to_set |
        TagReleaseExclusion.where(workspace_id: seat.workspace_id, seat_id: seat.id).pluck(:task_id).to_set
    end

    def task_and_skipped(seat, at: Time.current)
      return [ nil, [] ] unless may_claim?(seat, :task, at: at)

      excluded = excluded_builds(seat)
      scope = ordered_build_tasks(seat.workspace_id)
        .where(delegate_seat_id: [ nil, seat.id ])
        .where("tasks.minimum_strength_rank IS NULL OR tasks.minimum_strength_rank <= ?", seat.strength_rank)
      scope = scope.where.not(id: excluded) unless excluded.empty?
      tasks = scope.to_a
      overridden = overridden_builds(seat.workspace_id, [ seat.id ]).fetch(seat.id, [])
      first, rest = tasks.partition { |task| overridden.include?(task.id) }
      skipped = []
      rule = Rules::Checkers::GiveBackExclusion.blocking(seat.workspace_id)
      (first + rest).each do |task|
        next unless claim_standing?(seat, task) &&
          momentary?(seat, task, at: at, excluded_task_ids: excluded, check_give_back: false)

        return [ task, skipped ] unless give_back?(seat, task, rule: rule)

        skipped << task
      end
      [ nil, skipped ]
    end

    def give_back?(seat, task, review: nil, rule: Rules::Checkers::GiveBackExclusion.blocking(seat.workspace_id))
      !!rule && Rules::Scope.covers?(rule.version, task) &&
        Rules::Checkers::GiveBackExclusion.releases(task, review_id: review&.id).key?(seat.id)
    end

    # The open review the seat would claim now, or nil: the oldest
    # (reviews.created_at, then id, EN-23) with no reviewer, on a task In
    # review with no open hold, of the task's current round, that the seat
    # never built (L455, read from task.claimed), that the claim filter
    # does not leave out (RC-50), whose provider the provider rule allows,
    # and, for a seat the app runs, one it is placed for (HD-4). nil too
    # when the seat may not claim.
    #
    # The provider asked about is that of the account the review would run
    # on (milestone 4 plan RD-50, L451): for a seat the app runs, the
    # credential its run is on (SeatRuns.run_credential_id), which is the
    # one the claim records; for a seat that connects on its own, its own.
    def next_review(seat, at: Time.current)
      review_and_skipped(seat, at: at).first
    end

    # What review claim-next does for the seat, as [review, skipped]: the
    # review next_review takes (or nil), and, in claim order, the open
    # reviews before it (all of them when none is taken) that it passed
    # over because the claim filter leaves them out or the provider rule
    # refuses the seat's account: those the provider rule keeps from a seat
    # that is otherwise eligible (L297, RC-50, milestone 4 plan RD-12). A
    # review the seat built, and one it is not placed for, is passed over
    # for another reason and is not among them. [nil, []] when the seat may
    # not claim.
    def review_and_skipped(seat, at: Time.current)
      return [ nil, [] ] unless may_claim?(seat, :review, at: at)

      excluded = Gating.claimable_filter(seat_id: seat.id, kind: :review).excluded_review_ids
      provider = Providers.seat_review_provider(seat)
      return [ nil, [] ] if general_cannot_review?(seat, provider)

      skipped = []
      rule = Rules::Checkers::GiveBackExclusion.blocking(seat.workspace_id)
      reviews = open_reviews(seat).to_a
      allowed = reviews.empty? ? {} : Gating.provider_allowed_by_task(task_ids: reviews.map(&:task_id).uniq, provider: provider)
      reviews.each do |review|
        if excluded.include?(review.id) || !allowed.fetch(review.task_id)
          skipped << review
        elsif placed_for?(seat, review, at)
          return [ review, skipped ] unless rule && give_back?(seat, Task.find(review.task_id), review: review, rule: rule)

          skipped << review
        end
      end
      [ nil, skipped ]
    end

    # Whether the seat may take the review now, whatever it holds and
    # whatever hold is on the task (milestone 4 plan RD-51, SM-42): a
    # reviewer seat, enabled, not paused and not removed, that never built
    # the task (L455), whose review would run on an account the provider
    # rule allows. For a seat the app runs that is the account its run
    # belongs on (Candidates rule 2, HD-4: its first available candidate),
    # which must also be the first one rule 3 keeps for the review: a seat
    # whose accounts are all limited or signed out has none, and one whose
    # run belongs on an account of a provider that built the task is never
    # placed for it. A seat that connects on its own reviews on its own
    # provider. The rule's answer is Gating's (provider_allowed?, HE-41),
    # always yes while the rule is off.
    #
    # facts: a ReviewFacts of the review, to share what it reads about the
    # review among the seats asked about it.
    def may_review?(seat, review, at: Time.current, check_give_back: true, facts: ReviewFacts.new(review))
      return false unless seat && Roles.acts_as?(seat.role, "reviewer") && seat.enabled && !seat.paused && seat.removed_at.nil?
      return false unless Permissions.works?(seat)
      return false if facts.built_by?(seat)
      # FR-208: an added agent never reviews, and no seat reviews
      # work of its own lineage.
      return false unless facts.may_judge?(seat)
      return false if AgentActions.review_excluded?(seat, review.task_id)
      if check_give_back && (rule = Rules::Checkers::GiveBackExclusion.blocking(seat.workspace_id))
        return false if give_back?(seat, Task.find(review.task_id), review: review, rule: rule)
      end
      return facts.provider_allowed?(seat.provider) unless seat.credential_id

      credentials = facts.credentials_for(seat)
      account = Candidates.first_available(seat, nil, at, credentials: credentials)
      !account.nil? && !general_cannot_review?(seat, account.provider) && facts.provider_allowed?(account.provider) &&
        Candidates.first_available(seat, review, at, credentials: credentials, review_facts: facts)&.id == account.id
    end

    # Whether the failed review's previous builder is free (state machine
    # guard builder_free): it holds nothing and is enabled, not paused and
    # not removed, and, for a seat the app runs, one of its candidates is
    # available for the task at at (HE-14); its run need not be on it yet:
    # the fresh lease starts on the first of them and the run follows
    # (HD-1). It reads the rows, for a General seat too: a task or a review
    # whose lease is past its due time is still held until a timer ends the
    # lease, and one seat holds one task (the unique index on
    # tasks.holder_seat_id). FailReview first ends the builder's leases
    # that are past their due time (Timers.apply_held_by), as the claims end
    # the leases in their way (Timers.apply_claimable); a task that waits in
    # Finishing gets its lease in the command that ends the lapsed one.
    # BuilderFacts answers the same for many builders and tasks at once.
    def builder_free?(seat, task = nil, at: Time.current)
      return false unless seat&.enabled && !seat.paused && seat.removed_at.nil?
      return false if holds_rows?(seat) || holds_anything?(seat, at: at)

      seat.credential_id.nil? || !Candidates.first_available(seat, task, at).nil?
    end

    # The refusals that keep a seat from acting on a task as its holder, in
    # precedence order: lease_expired when its latest lease ended at its
    # due time (EN-15), task_cancelled when it held the task when it was
    # cancelled (L207), else not_holder when it does not hold the task now;
    # and forbidden when it is not of the role (L548).
    def task_refusals(task, seat, role: "builder")
      codes = []
      codes << lost_task_refusal(task, seat) unless task.holder_seat_id == seat.id
      codes << "forbidden" unless Roles.acts_as?(seat.role, role)
      codes
    end

    # The same for a reviewer and the review it acts on: it holds a review
    # while it is the review's reviewer and no verdict is given (DB-20).
    def review_refusals(review, seat)
      codes = []
      codes << lost_review_refusal(review, seat) unless review.reviewer_seat_id == seat.id && review.verdict.nil?
      codes << "forbidden" unless Roles.acts_as?(seat.role, "reviewer")
      codes
    end

    # Whether any hold is open on the task (L174).
    def on_hold?(task)
      Hold.where(workspace_id: task.workspace_id, task_id: task.id, closed_at: nil).exists?
    end

    def lost_task_refusal(task, seat)
      return "lease_expired" if Leases.ended_by_expiry?(task, seat)
      return "task_cancelled" if held_when_cancelled?(task, seat)

      "not_holder"
    end

    def lost_review_refusal(review, seat)
      return "lease_expired" if review.verdict.nil? && Leases.ended_by_expiry?(review, seat)
      return "task_cancelled" if reviewed_when_cancelled?(review, seat)

      "not_holder"
    end

    def rework_free?(seat, task, at:)
      seat && Delegations.admits?(task, seat) && Permissions.builds?(seat) && builder_free?(seat, task, at: at)
    end

    # Whether a task or an open review row names the seat, whatever its
    # lease's due time.
    def holds_rows?(seat)
      Task.where(workspace_id: seat.workspace_id, holder_seat_id: seat.id).exists? ||
        Review.where(workspace_id: seat.workspace_id, reviewer_seat_id: seat.id, verdict: nil).exists?
    end

    def holds_anything?(seat, at: Time.current)
      tasks = Task.where(workspace_id: seat.workspace_id, holder_seat_id: seat.id)
      reviews = Review.where(workspace_id: seat.workspace_id, reviewer_seat_id: seat.id, verdict: nil)
      return tasks.exists? || reviews.exists? unless seat.role == "general"

      live = "lease_due_at IS NULL OR lease_due_at > ?"
      tasks.where(live, at).exists? || reviews.where(live, at).exists? || Jobs.held(seat, at).present?
    end

    # A General runner whose login's harness cannot review cannot take a
    # review (GA-9, FR-063): today a Gemini login's, Antigravity.
    def general_cannot_review?(seat, provider)
      seat.role == "general" && seat.credential_id.present? && Providers.cannot_review?(provider)
    end

    # HD-4: a seat that connects on its own always; a seat the app runs
    # when its run is on its first candidate available at at for the work
    # (nil asks rule 2 only). Its run is on the credential its token was
    # issued for, or its own for a token issued before that was recorded
    # (SeatRuns.run_credential_id, HD-3). Public: a provisional claim asks
    # it again when its check settles (Entries::Claim).
    def placed_for?(seat, work, at)
      return true unless seat.credential_id

      first = Candidates.first_available(seat, work, at)
      !first.nil? && SeatRuns.run_credential_id(seat) == first.id
    end

    # The open reviews a reviewer seat may be offered, in claim order
    # (EN-23): no reviewer and no verdict, of the task's current round, on a
    # task In review with no open hold, that the seat never built (L455).
    # A task with Deploy a live app is offered once its work snapshot is
    # recorded (FR-173).
    def open_reviews(seat)
      reviews = unexcluded_reviews(seat)
        .joins("JOIN tasks ON tasks.id = reviews.task_id AND tasks.round = reviews.round")
        .where(workspace_id: seat.workspace_id, verdict: nil, reviewer_seat_id: nil, tasks: { state: "in_review" })
        .where.not(task_id: open_hold_task_ids(seat.workspace_id))
        .where("reviews.snapshot_hash IS NOT NULL OR NOT EXISTS (SELECT 1 FROM actions WHERE actions.task_id = reviews.task_id " \
               "AND actions.kind = ? AND actions.state NOT IN (?))", HostedApps::DEPLOY, HostedApps::ENDED)
        .where.not(task_id: built_by(seat))
        .order("reviews.created_at", "reviews.id")
      # FR-208: no review of work of the seat's lineage.
      excluded = AgentManagement.unjudgeable_task_ids(seat)
      excluded ? reviews.where.not(task_id: excluded) : reviews
    end

    # FR-211: while the switch of FR-210 is on, no seat is offered the
    # review of a task it added, or of one added from a task it added or
    # held (AgentActions.review_excluded_task_ids).
    def unexcluded_reviews(seat)
      return Review.all unless AgentActions.enabled?

      Review.where.not(task_id: AgentActions.review_excluded_task_ids(seat))
    end

    # RD-14: the ids of those tasks on which the seat has a failed
    # task.before_claim check of the task's current round that the owner
    # overrode, whose input hash is that of the task's current contract
    # version and this seat (hooks.json: the two inputs the hook hashes).
    def overridden_builds(workspace_id, seat_ids)
      rows = RuleCheck.where(workspace_id: workspace_id, hook: CLAIM_HOOK, subject_kind: "seat",
        subject_id: seat_ids, result: "failed").where.not(overridden_at: nil)
        .pluck(:task_id, :subject_id, :round, :input_hash)
      tasks = Task.where(workspace_id: workspace_id, id: rows.map(&:first)).index_by(&:id)
      rows.each_with_object({}) do |(task_id, seat_id, round, hash), accepted|
        task = tasks[task_id]
        next unless task && task.round == round && hash == Rules::ClaimGate.hash_for(task, seat_id)

        (accepted[seat_id] ||= Set.new) << task_id
      end
    end

    # A preview counts an expired Working lease as Ready, cancels its pending
    # submit, and closes seat-bound holds just as BuilderLeaseExpiry does.
    def ordered_build_tasks(workspace_id, expired_task_ids: [], withdrawn_checks: [])
      tasks = Task.where(workspace_id: workspace_id)
      holds = Hold.where(workspace_id: workspace_id, closed_at: nil)
      pending = PendingTransition.where(workspace_id: workspace_id, state: "pending").select(:task_id)
      ready = tasks.where(state: "ready", holder_seat_id: nil)
        .where.not(id: holds.select(:task_id)).where.not(id: pending).where.not(id: waiting_task_ids(workspace_id))
      if expired_task_ids.any?
        remaining = holds.where.not(reason: Holds::SEAT_BOUND)
        if withdrawn_checks.any?
          closed_checks = holds.where(reason: Holds::CHECK_HOLDS, rule_check_id: withdrawn_checks).select(:id)
          remaining = remaining.where.not(id: closed_checks)
        end
        ready = ready.or(tasks.where(state: "working", id: expired_task_ids).where.not(id: remaining.select(:task_id)))
      end
      ready.where("tasks.project_id IS NULL OR tasks.project_id NOT IN (SELECT id FROM projects WHERE paused)")
        .order(PRIORITY_ORDER, :created_at, :id)
    end

    # The tasks with an open Wait tag, which are offered to nobody (FR-223).
    def waiting_task_ids(workspace_id)
      TaskTag.where(workspace_id: workspace_id, kind: "wait", state: "open", removed_at: nil).select(:task_id)
    end

    def open_hold_task_ids(workspace_id)
      Hold.where(workspace_id: workspace_id, closed_at: nil).select(:task_id)
    end

    # The tasks the seat ever had a builder lease on (L455).
    def built_by(seat)
      builder_grants(seat.workspace_id).where("payload ->> 'seat_id' = ?", seat.id).select(:task_id)
    end

    # The workspace's builder grants (task.claimed), each naming its seat in
    # payload seat_id: what built_by and ReviewFacts read.
    def builder_grants(workspace_id)
      Event.where(workspace_id: workspace_id, type: Leases::BUILDER_GRANT)
    end

    # Whether the seat held the task when it was cancelled (PRD Terms,
    # Holder; L207): the task's holder when the owner sent the cancel, as
    # the log gives it by the replay's holder rules (Replay.task_holder,
    # DB-43), from the task's events before the cancelling command's first
    # (its key, time and actor): Cancel withdraws a provisional claim's
    # checks before task.cancelled (EN-30). Those rules, which the tables
    # agree with (leverage:verify_log):
    #
    #   sets    task.claimed (seat_id); an event naming lease_seat_id (a
    #           failed review's or a rework's fresh lease, Offer task
    #           again, an approved action's lease); the blocking
    #           check.queued of a provisional claim (claimant_seat_id)
    #   clears  task.submitted, task.released, task.lease_expired,
    #           task.returned (a contract edit), task.done, a failed review
    #           or a return for rework with no fresh lease, the action
    #           event that leaves the builder only Deploy a live app
    #           (FR-179); a provisional claim's lapse: its checks failed,
    #           erred or were all withdrawn, a hold opened, or its checks
    #           passed in a command that wrote no task.claimed (HD-4)
    def held_when_cancelled?(task, seat)
      return false unless task.state == "cancelled"

      events = Event.where(workspace_id: task.workspace_id, task_id: task.id).order(:seq).to_a
      cancelled = events.rindex { |event| event.type == "task.cancelled" }
      return false unless cancelled

      first = cancelled
      first -= 1 while first.positive? && same_command?(events[first - 1], events[cancelled])
      deploys = Action.where(workspace_id: task.workspace_id, task_id: task.id, kind: HostedApps::DEPLOY).pluck(:id).to_set
      Replay.task_holder(events.first(first), at: events[cancelled].at, deploys: deploys) == seat.id
    end

    def same_command?(event, other)
      %i[command_id at actor_kind actor_id].all? { |field| event.public_send(field) == other.public_send(field) }
    end
    # Whether the seat held the review when its task was cancelled.
    def reviewed_when_cancelled?(review, seat)
      holder = nil
      Event.where(workspace_id: review.workspace_id, task_id: review.task_id).order(:seq).each do |event|
        if event.subject_kind == "review" && event.subject_id == review.id
          case event.type
          when "review.started" then holder = event.actor_id
          when "review.released", "review.lease_expired", "review.passed", "review.failed" then holder = nil
          end
        elsif event.type == "task.cancelled"
          return holder == seat.id
        end
      end
      false
    end

    private_class_method :lost_task_refusal, :lost_review_refusal, :open_reviews, :builder_at_rank?, :reviewed?,
      :open_hold_task_ids, :held_when_cancelled?, :same_command?, :reviewed_when_cancelled?
  end
end
