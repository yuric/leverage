module Leverage
  # Gives completed decisions back to the task's previous builder.
  module Finishing
    GRANT_LIMIT = 5
    BUILDER_RELEASE_EVENTS = %w[task.submitted task.released].freeze

    module_function

    def settle(ctx, task, by:)
      return unless task.state == "finishing" && Actions.approvals_complete?(task)
      return complete(ctx, task) if Actions.all_resolved?(task)
      # Only Deploy a live app is left: it is the helper's, the task waits
      # for its receipt (FR-177, FR-179), and the builder's part is done.
      return finish_builder_part(ctx, task) unless Actions.first_approved_open(task)

      seat = builder(task)
      return lose_builder(ctx, task, cause: by) unless seat&.enabled && seat.removed_at.nil?

      return unless by&.type == "hold.closed" && by.payload["lease_seat_id"]

      task.reload
      grant_lease(ctx, task, seat, paused: Holds.pausing?(task))
      place_lease(ctx, task, seat, cause: by)
    end

    # Completes a task (ADR 0015): its lease ends, it is Done with no holder
    # and no resume pending, task.done is written (which resolves the
    # Blocked tags naming it, TaskTags.on_done) and its question jobs are
    # withdrawn. Every path to Done calls this: settle, Report action
    # done and Record deploy receipt for the last open action, and Review
    # passes with no outward action. Context#emit refuses task.done
    # anywhere else (test/engine/one_completion_test.rb). Returns the
    # task.done Event.
    def complete(ctx, task)
      Leases.end_lease(ctx, task)
      task.update!(state: "done", holder_seat_id: nil, resume_pending_since: nil)
      done = ctx.completing_task { ctx.emit("task.done", task: task, payload: {}) }
      Questions.withdraw_jobs(ctx, task)
      done
    end

    # FR-179: when no action waits for a decision and only Deploy a live
    # app is left approved or started, the builder's lease ends and no seat
    # holds the task. No event of its own: the action event that settled
    # the builder's last action is where the replay clears the holder.
    def finish_builder_part(ctx, task)
      task = Task.find(task.id)
      return unless builder_part_done?(task)

      Leases.end_lease(ctx, task)
      task.update!(holder_seat_id: nil, resume_pending_since: nil)
    end

    def builder_part_done?(task)
      task.state == "finishing" && task.holder_seat_id.present? && Actions.approvals_complete?(task) &&
        Actions.first_approved_open(task).nil? && Actions.for_task(task).where(kind: HostedApps::DEPLOY, state: Actions::OPEN).exists?
    end

    def reenter_action(ctx, action, trigger)
      task = builder_task(action)
      return unless task.state == "finishing" && action.state == "requested"
      return if Actions.owner_approval_holds(action).any?

      Transitions::Gate.reenter_action(ctx, action, trigger)
    end

    def after_command(ctx)
      return unless ctx.workspace

      candidates = waiting_tasks(Task.where(workspace_id: ctx.workspace.id))
      return if candidates.empty?

      # Whether each builder is free (builder_free? for an action lease)
      # from reads of all the builders at once: while they are busy every
      # waiting task is asked about after every command (finding SP-2).
      seats = builders(candidates)
      facts = Eligibility::BuilderFacts.new(ctx.workspace.id, seats.values, candidates, at: ctx.at)
      grants = 0
      candidates.each do |task|
        seat = seats[task.builder_seat_id]
        next unless facts.free?(seat, task)

        entry = Transitions::Entries::GrantActionLease.new
        release = ctx.events.reverse.find do |event|
          BUILDER_RELEASE_EVENTS.include?(event.type) && event.actor_kind == "seat" &&
            event.actor_id == task.builder_seat_id
        end
        as_app(ctx, "grant_action_lease", { "id" => task.id }, key: ctx.request.key, cause_id: release&.id) do
          entry.load(ctx)
          if entry.refusals(ctx).empty?
            # A builder holds one task: its later waiting tasks wait.
            facts.held!(seat) if entry.perform(ctx)
            grants += 1
          end
        end
        break if grants == GRANT_LIMIT
      end
    end

    # For an action lease, also whether the task would leave its builder an
    # approved action that is not Deploy a live app (FR-179): approving
    # names the action being approved.
    def builder_free?(task, lease: :action, at: Time.current, approving: nil)
      return false if lease == :action && approving && !lease_work?(task, approving)

      seat = builder(task)
      case lease
      when :task then Eligibility.rework_free?(seat, task, at: at)
      when :action then Eligibility.builder_free?(seat, task, at: at)
      else raise ArgumentError, "Unknown lease kind #{lease.inspect}"
      end
    end

    # Whether a builder lease would have work: an approved or started
    # action that is not Deploy a live app, counting the one being approved.
    def lease_work?(task, approving = nil)
      return true if approving && !HostedApps.deploy?(approving)

      Actions.first_approved_open(task).present?
    end

    def builder_holds_task?(task)
      seat = builder(task)
      seat&.enabled && !seat.paused && seat.removed_at.nil? && task.holder_seat_id == seat.id
    end

    def waiting_for(seat)
      waiting_tasks(Task.where(workspace_id: seat.workspace_id, builder_seat_id: seat.id))
    end

    def lose_builder(ctx, task, cause:)
      actions = Actions.for_task(task).where(state: Actions::OPEN).where.not(kind: HostedApps::DEPLOY).to_a
      return if actions.empty? || Holds.open_holds(task).any? { |hold| hold.reason == "action_unconfirmed" }

      open_unconfirmed(ctx, task, actions, cause: cause)
    end

    # A review can return to Finishing with an outward action left
    # started by an earlier builder during image recovery (FR-180).
    # The new lease never authorizes repeating it. Each such action gets
    # its own owner decision even when several were in flight.
    def confirm_carried_actions(ctx, task, cause:)
      Actions.for_task(task).where(state: "started").where.not(kind: HostedApps::DEPLOY).each do |action|
        open_unconfirmed(ctx, task, [ action ], cause: cause, action_id: action.id)
      end
    end

    def open_unconfirmed(ctx, task, actions, cause:, action_id: nil)
      first = actions.first
      announced = Event.where(workspace_id: task.workspace_id, task_id: task.id, round: task.round,
        type: "action.started", subject_id: actions.map(&:id)).exists?
      Holds.open(ctx, task: task, reason: "action_unconfirmed", action_id: action_id, cause_id: cause&.id,
        facts: { action_ids: actions.map(&:id), approved_by_kind: first.approved_by_kind,
                 approved_by_id: first.approved_by_id, builder_announced_start: announced || actions.any? { |action| action.state == "started" } })
    end

    # The owner_approval hold of a requested action. The helper's Record
    # image digest opens it as the app the helper is (trace 29); any other
    # command as the app.
    def open_owner_approval(ctx, action, check: nil, cause: nil)
      return if action.state != "requested" || Actions.owner_approval_holds(action).any?

      as = ctx.request.caller_kind == "helper" ? { actor_kind: "app", actor_id: ctx.request.caller_id } : {}
      Holds.open(ctx, task: builder_task(action), reason: "owner_approval", action_id: action.id, rule_id: check&.rule_id,
        rule_check_id: check&.id, cause_id: cause&.id, facts: { action_id: action.id }, **as)
    end

    def prepare_lease(ctx, task, except_holds: [])
      return unless task.state == "finishing" && task.holder_seat_id.nil? &&
        Actions.approvals_complete?(task) && Actions.first_approved_open(task)
      return if (Holds.open_holds(task) - except_holds).any?

      seat = builder(task)
      return unless Eligibility.builder_free?(seat, task, at: ctx.at)

      grant_lease(ctx, task, seat, paused: except_holds.any? { |hold| Holds.pauses?(hold.reason) })
      seat
    end

    def grant_lease(ctx, task, seat, paused:)
      task.update!(holder_seat_id: seat.id, resume_pending_since: nil)
      Leases.grant(ctx, task, paused: paused)
    end

    def place_lease(ctx, task, seat, cause:)
      return unless seat&.credential_id

      candidate = Candidates.first_available(seat, task, ctx.at)
      return unless candidate

      if task.credential_id == candidate.id
        SeatRuns.ensure_run_on(ctx, seat, candidate, task)
      else
        from = Credential.find_by(id: task.credential_id, workspace_id: task.workspace_id)
        Handoff.switch(ctx, seat: seat, to: candidate, from: from, cause: cause, task: task)
      end
    end

    def as_app(ctx, command, params, key: nil, cause_id: nil)
      request = PendingTransitions::Requested.new(command: command, workspace_id: ctx.workspace.id,
        requester_kind: nil, requester_id: nil, command_key: key, params: params)
      ctx.as_requester(request, cause_id: cause_id) { yield }
    end

    # The waiting tasks in grant order (ADR 0015): by the effective time of
    # the completing approval or waiver, then the task id.
    def waiting_tasks(scope)
      tasks = waiting_scope(scope).to_a
      approved = last_approvals(tasks)
      tasks.sort_by { |task| [ approved[task.id] || task.updated_at, task.id ] }
    end

    # The effective time of each task's last action.approved or
    # action.waived of its current round, read for all of them at once.
    def last_approvals(tasks)
      return {} if tasks.empty?

      Event.joins("JOIN tasks ON tasks.id = events.task_id AND tasks.round = events.round")
        .where(workspace_id: tasks.first.workspace_id, task_id: tasks.map(&:id), type: %w[action.approved action.waived])
        .order("events.task_id", "events.seq DESC")
        .pluck(Arel.sql("DISTINCT ON (events.task_id) events.task_id"), "events.effective_at").to_h
    end

    def waiting_scope(scope)
      # The helper owns a deploy. Only an open builder action prevents a new claim.
      scope.where(state: "finishing", holder_seat_id: nil)
        .where.not(id: Hold.where(closed_at: nil).select(:task_id))
        .where(id: Action.where(state: Actions::OPEN).where.not(kind: HostedApps::DEPLOY).select(:task_id))
        .where.not(id: Action.where.not(state: Actions::OPEN + Actions::RESOLVED).select(:task_id))
    end

    def builder(task)
      Seat.find_by(workspace_id: task.workspace_id, id: task.builder_seat_id, role: Roles.roles_acting_as("builder")) if task.builder_seat_id
    end

    # The builder seats of tasks, by id: what builder reads for each task.
    def builders(tasks)
      ids = tasks.filter_map(&:builder_seat_id).uniq
      return {} if ids.empty?

      Seat.where(workspace_id: tasks.first.workspace_id, id: ids, role: Roles.roles_acting_as("builder")).index_by(&:id)
    end

    def builder_task(action) = Task.find_by!(id: action.task_id, workspace_id: action.workspace_id)

    private_class_method :builder, :builders, :builder_task, :waiting_tasks, :last_approvals, :grant_lease
  end
end
