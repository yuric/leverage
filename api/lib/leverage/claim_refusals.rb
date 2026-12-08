module Leverage
  # An informational Needs you item while every otherwise eligible builder
  # has given the Ready task back. It never holds the task.
  module ClaimRefusals
    ITEM = "refused_for_every_agent".freeze
    EXCLUSION = Rules::Checkers::GiveBackExclusion
    TASK_EVENTS = %w[task.claimed task.ready task.returned task.released task.promoted task.contract_changed
                     task.returned_for_rework question.answered task.submitted check.overridden].freeze
    # A tag event changes whether a task is offered only through a Wait tag
    # (FR-222), so a Blocked or Warning tag, which a Done on another task
    # resolves, re-checks nothing.
    TAG_EVENTS = %w[task.tag_added task.tag_changed task.tag_removed task.tag_resolved].freeze
    WORKSPACE_COMMANDS = %w[connect_seat change_seat pause_seat resume_seat remove_seat install_shipped_rules
                            enable_rule disable_rule save_rule revert_rule reviewer_eligibility].freeze

    module_function

    def after_command(ctx, entry)
      return unless ctx.workspace

      all = WORKSPACE_COMMANDS.include?(entry.command)
      # An unchanged seat request writes no event (change_seat's row), as
      # in ReviewerEligibility. The sweep's reviewer_eligibility timer
      # handles what changed without a command, such as a seat going quiet.
      all = false if entry.command == "change_seat" && ctx.events.none? { |event| event.type == "seat.changed" }
      changes = ctx.events.select { |event| TASK_EVENTS.include?(event.type) || wait_event?(event) }.index_by(&:task_id)
      return if !all && changes.empty?

      scope = Task.where(workspace_id: ctx.workspace.id)
      items = InboxItem.where(workspace_id: ctx.workspace.id, kind: ITEM, state: "open", hold_id: nil, about_kind: "task")
      unless all
        scope = scope.where(id: changes.keys)
        items = items.where(about_id: changes.keys)
      end
      items = items.index_by(&:about_id)
      rule = EXCLUSION.blocking(ctx.workspace.id)
      ready = scope.where(state: "ready", holder_seat_id: nil).where(id: EXCLUSION.active_releases(ctx.workspace.id).select(:task_id)) if rule
      tasks = scope.where(id: items.keys)
      tasks = tasks.or(scope.where(id: ready.select(:id))) if ready
      seats = builders(ctx.workspace.id) if rule
      excluded_tasks = Hash.new do |cache, seat_id|
        cache[seat_id] = Gating.claimable_filter(seat_id: seat_id, kind: :task).excluded_task_ids.to_set
      end
      tasks.each { |task| reconcile(ctx, task, rule, seats, items[task.id], changes[task.id], excluded_tasks) }
    end

    # A change to or from Wait: its kind is Wait, or a tag changed kind.
    def wait_event?(event)
      TAG_EVENTS.include?(event.type) && (event.payload.to_h.with_indifferent_access[:kind] == "wait" || event.type == "task.tag_changed")
    end

    def reconcile(ctx, task, rule, seats, item, cause, excluded_tasks)
      wanted = rule && task.state == "ready" && !TaskTags.waiting?(task) && Rules::Scope.covers?(rule.version, task) && refused?(task, seats, ctx.at, excluded_tasks)
      if wanted && !item
        item = InboxItem.create!(workspace_id: task.workspace_id, kind: ITEM, about_kind: "task", about_id: task.id,
          facts: { "rule_id" => rule.rule.id, "rule_check_id" => nil }, opened_at: ctx.at, choices: InboxSolutions.choice_ids(ITEM) - [ "override_once" ])
        ctx.emit("inbox.opened", task: task, subject: item, actor_kind: "app", actor_id: nil,
          cause_id: cause&.id, payload: { kind: ITEM })
      elsif !wanted && item
        kind, id = ctx.actor
        kind, id = "app", nil if kind == "seat" || kind == "helper"
        item.update!(state: "resolved", resolved_by_kind: kind, resolved_by_id: id, resolved_at: ctx.at)
        choice = ctx.request.command == "disable_rule" ? "turn_rule_off" : nil
        choice = "edit_contract" if ctx.request.command == "edit_contract"
        ctx.emit("inbox.resolved", task: task, subject: item, actor_kind: kind, actor_id: id,
          cause_id: cause&.id, payload: { choice: choice })
      end
    end

    def refused?(task, seats, at, excluded_tasks)
      releases = EXCLUSION.releases(task)
      return false if releases.empty?

      standing = seats.select { |seat| Eligibility.claim_standing?(seat, task) }
      standing.any? { |seat| releases.key?(seat.id) } && standing.none? do |seat|
        !releases.key?(seat.id) && connected?(seat, task, at) &&
          !excluded_tasks[seat.id].include?(task.id)
      end
    end

    def connected?(seat, task, at)
      recent = RolePresence.polled?(seat, at)
      return recent && seat.token_hash.present? unless seat.credential_id

      (recent || seat.run_state == "running") && Candidates.first_available(seat, task, at).present?
    end

    def builders(workspace_id)
      Seat.where(workspace_id: workspace_id, enabled: true, paused: false, removed_at: nil,
        role: Roles.roles_acting_as("builder"))
    end

    private_class_method :reconcile, :refused?, :connected?, :builders
  end
end
