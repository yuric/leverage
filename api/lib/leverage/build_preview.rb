module Leverage
  # Read the task a claim would select for each free builder in one snapshot.
  # The candidates are shared. Stop reading as soon as each seat has an offer.
  class BuildPreview
    PAGE = 128
    Requirements = Data.define(:acts, :commands) do
      def self.for(workspace_id, ids)
        new(Action.where(workspace_id: workspace_id, task_id: ids, state: Candidates::ACTING_STATES).distinct.pluck(:task_id).to_set,
          Criterion.where(workspace_id: workspace_id, task_id: ids, kind: "build", removed_at: nil)
            .where.not(state: "passed").distinct.pluck(:task_id).to_set)
      end
    end

    def initialize(workspace_id, at, seats, credentials)
      @workspace_id = workspace_id
      @builders = seats.select { |seat| Roles.acts_as?(seat.role, "builder") && Permissions.builds?(seat) && !seat.paused }
      @accounts = @builders.filter_map do |seat|
        next unless seat.credential_id

        candidates = Candidates.for(seat, credentials: credentials).select { |account| Candidates.available?(account, at) }
        [ seat.id, candidates ]
      end.to_h
    end

    def call(occupied:, expired:, withdrawn_checks:)
      seats = @builders.reject do |seat|
        occupied.include?(seat.id) || (seat.credential_id && @accounts.fetch(seat.id).first&.id != SeatRuns.run_credential_id(seat))
      end
      return {} if seats.empty?

      waiting = Finishing.waiting_scope(Task.where(workspace_id: @workspace_id, builder_seat_id: seats.map(&:id))).distinct.pluck(:builder_seat_id)
      seats.reject! { |seat| waiting.include?(seat.id) }
      return {} if seats.empty?

      ids = seats.map(&:id)
      @failures = Rules::ClaimFilter.failed_builds(@workspace_id, ids)
      @overrides = Eligibility.overridden_builds(@workspace_id, ids)
      @give_back = Rules::Checkers::GiveBackExclusion.blocking(@workspace_id)
      @releases = if @give_back
        Rules::Checkers::GiveBackExclusion.active_releases(@workspace_id).where(actor_id: ids).pluck(:actor_id, :task_id).to_set
      end
      if @give_back&.version&.scope_kind == "action_kinds"
        @release_actions = Rules::Scope.contract_actions(@workspace_id, @releases.map(&:last).uniq)
      end
      blocked = Rules::ClaimFilter.budget_task_ids(@workspace_id, expired_task_ids: expired)
      tasks = Eligibility.ordered_build_tasks(@workspace_id, expired_task_ids: expired, withdrawn_checks: withdrawn_checks).where.not(id: blocked)
        .select(:id, :title, :project_id, :workspace_id, :minimum_strength_rank)
      offers = {}
      if @overrides.any?
        preferred = tasks.where(id: @overrides.values.flat_map(&:to_a))
        choose(preferred, seats, offers, preferred: true)
      end
      choose(tasks, seats, offers, preferred: false)
      offers
    end

    private

    def choose(scope, seats, offers, preferred:)
      remaining = seats.reject { |seat| offers.key?(seat.id) || (preferred && !@overrides.key?(seat.id)) }
      return if remaining.empty?

      scope = scope.where("tasks.minimum_strength_rank IS NULL OR tasks.minimum_strength_rank <= ?", remaining.map(&:strength_rank).max)
      offset = 0
      loop do
        limit = offset.zero? ? 1 : PAGE
        page = scope.limit(limit).offset(offset).to_a
        ids = page.map(&:id)
        reviewed = Event.where(workspace_id: @workspace_id, task_id: ids, type: "review.started", actor_kind: "seat")
          .pluck(:actor_id, :task_id).to_set if remaining.any? { |seat| seat.role == "general" }
        history = ->(seat, task) { reviewed&.include?([ seat.id, task.id ]) }
        needs = Requirements.for(@workspace_id, ids) if remaining.any?(&:credential_id)
        page.each do |task|
          remaining.reject! do |seat|
            next false if preferred && !@overrides.fetch(seat.id).include?(task.id)
            next false if @failures[seat.id]&.include?(task.id)
            next false unless Eligibility.claim_standing?(seat, task, builders: @builders, reviewed: history)
            if @releases&.include?([ seat.id, task.id ])
              next false if Rules::Scope.covers?(@give_back.version, task, contract_actions: @release_actions&.fetch(task.id, []))
            end
            if seat.credential_id
              # Rule 2 already selected the first available account. If rule 3
              # excludes it the claim cannot run on that seat's present account.
              next false unless Candidates.passes_for_work?(seat, @accounts.fetch(seat.id).first, task, requirements: needs)
            end
            offers[seat.id] = task
          end
          break if remaining.empty?
        end
        break if remaining.empty? || page.size < limit

        offset += limit
      end
    end
  end
end
