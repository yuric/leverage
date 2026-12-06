module Leverage
  module Rules
    # What claim-next skips for one seat (RC-19, RC-50; milestone 4 plan
    # RD-12), read under the workspace lock by the claims and outside it by
    # GET /v1/next, both through Eligibility, so next never offers what the
    # claim would skip. It reads only.
    #
    #   tasks    those the seat failed a blocking task.before_claim gate on,
    #            on the current inputs (the task's contract version, its
    #            round, the rule's current version), and not overridden: a
    #            claim would reuse the stored failure (L421). An overridden
    #            failure is a task the seat may claim (RD-14 puts it first).
    #            Also skip tasks in projects at budget while the rule is on.
    #   reviews  those the provider rule keeps from the seat (RD-50).
    #
    # The tasks a seat ever held are left out of its reviews by Eligibility
    # itself (L455): that is built-in behaviour, not a rule, so a workspace
    # with no rule skips nothing here, as milestone 2's rule-free gating
    # did (RT-2).
    module ClaimFilter
      HOOK = "task.before_claim".freeze

      module_function

      # kind - :task or :review.
      #
      # Returns a Gating::ClaimFilter.
      def call(seat_id:, kind:)
        raise ArgumentError, "kind must be :task or :review, got #{kind.inspect}" unless %i[task review].include?(kind)

        seat = Seat.find_by(id: seat_id)
        tasks = []
        if seat && kind == :task
          failed = failed_builds(seat.workspace_id, [ seat.id ])
          tasks = failed.fetch(seat.id, []).to_a | budget_task_ids(seat.workspace_id)
        end
        reviews = seat && kind == :review ? refused_review_ids(seat) : []
        Gating::ClaimFilter.new(excluded_task_ids: tasks, excluded_review_ids: reviews)
      end

      # call(kind: :task) for many seats: the failed claim gates of all of
      # them and each workspace's budget-filtered tasks read once (issue
      # #379). Returns a Hash of each seat id to its Gating::ClaimFilter; a
      # seat that does not exist skips nothing, as in call.
      def for_tasks(seat_ids)
        excluded = {}
        Seat.where(id: seat_ids).pluck(:id, :workspace_id).group_by(&:last).each do |workspace_id, seats|
          ids = seats.map(&:first)
          failed = failed_builds(workspace_id, ids)
          budget = budget_task_ids(workspace_id)
          ids.each { |seat_id| excluded[seat_id] = failed.fetch(seat_id, []).to_a | budget }
        end
        seat_ids.to_h do |seat_id|
          [ seat_id, Gating::ClaimFilter.new(excluded_task_ids: excluded.fetch(seat_id, []), excluded_review_ids: []) ]
        end
      end

      def failed_builds(workspace_id, seat_ids)
        blocking = Catalog.at(workspace_id, HOOK).map(&:version)
          .select { |version| version.on_fail == "block" }.index_by(&:id)
        return {} if blocking.empty?

        rows = RuleCheck.where(workspace_id: workspace_id, hook: HOOK, subject_kind: "seat", subject_id: seat_ids,
          result: "failed", overridden_at: nil, rule_version_id: blocking.keys).order(:id)
          .pluck(:task_id, :subject_id, :round, :input_hash, :rule_version_id)
        tasks = Task.where(id: rows.map(&:first)).index_by(&:id)
        actions = Scope.contract_actions(workspace_id, tasks.keys) if blocking.values.any? { |version| version.scope_kind == "action_kinds" }
        rows.each_with_object({}) do |(task_id, seat_id, round, input_hash, version_id), excluded|
          task = tasks[task_id]
          next unless task && round == task.round && input_hash == ClaimGate.hash_for(task, seat_id)

          next unless Scope.covers?(blocking.fetch(version_id), task, contract_actions: actions&.fetch(task_id, []))

          (excluded[seat_id] ||= Set.new) << task_id
        end
      end

      def budget_task_ids(workspace_id, expired_task_ids: [])
        policy = Catalog.at(workspace_id, "cost.reported")
          .find { |entry| entry.version.checker_function == "pause_project_at_budget" }
        return [] unless policy

        projects = Checkers::PauseProjectAtBudget.projects_at_budget(workspace_id)
        scope = Task.where(workspace_id: workspace_id, project_id: projects.select(:id))
        tasks = scope.where(state: "ready").or(scope.where(id: expired_task_ids)).order(:id)
        return tasks.ids if policy.version.scope_kind == "all_tasks"

        actions = Scope.contract_actions(workspace_id, tasks.select(:id)) if policy.version.scope_kind == "action_kinds"
        tasks.filter_map { |task| task.id if Scope.covers?(policy.version, task, contract_actions: actions&.fetch(task.id, [])) }
      end

      def refused_review_ids(seat)
        reviews = Review.joins("JOIN tasks ON tasks.id = reviews.task_id AND tasks.round = reviews.round")
          .where(workspace_id: seat.workspace_id, verdict: nil, tasks: { state: "in_review" }).pluck(:id, :task_id)
        return [] if reviews.empty?

        provider = Providers.run_review_provider(seat)
        allowed = ProviderRule.allowed_by_task(reviews.map(&:last).uniq, provider)
        reviews.reject { |_, task_id| allowed.fetch(task_id) }.map(&:first)
      end

      private_class_method :refused_review_ids
    end
  end
end
