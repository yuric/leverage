module Leverage
  # Contract definitions and the action state machine. Content stays on rows.
  module Actions
    DefinitionChanges = Data.define(:added_ids, :removed_ids)
    OPEN = %w[approved started].freeze
    RESOLVED = %w[done waived].freeze

    module_function

    # An action keeps its row, and its state, where the new contract has
    # the same kind and description at the same position; any other is
    # removed and added anew. The task's Deploy a live app (at most one),
    # open or waived (kept_deploy), keeps its
    # row wherever the new contract has a deploy, with the
    # description and position the contract gives it: the hosting service
    # binds the task's app to that action's id, so a new id would get
    # binding_mismatch and leave the reserved place with no action to take
    # it down (hosting-api.md, push grants). Descriptions and positions
    # live on rows, never in events, so replay is unchanged.
    #
    # Once an action may carry an agent's mark or a condition (the switch
    # of FR-210 is on, or the task already has one), actions are matched by
    # identity instead (FR-211, by_identity), and each new action records
    # added_by, the seat of an agent's Add task (AgentActions.added_by).
    def create_for(task, inputs, added_by: nil)
      inputs = AgentActions.normalize(inputs)
      existing = for_task(task).to_a
      return by_identity(task, existing, inputs, added_by) if identity?(existing, inputs, added_by)

      deploy = kept_deploy(task, existing, inputs)
      previous = existing.excluding(deploy).index_by(&:position)
      # Out of the way of the positions written below (unique per task).
      deploy&.update!(position: -deploy.position)
      added = []
      removed = []
      inputs.each_with_index do |input, index|
        position = index + 1
        old = previous.delete(position)
        fields = input.symbolize_keys.slice(:kind, :description)
        next if old && old.kind == fields[:kind] && old.description == fields[:description]

        removed << remove_definition(old) if old
        if deploy && fields[:kind] == HostedApps::DEPLOY
          deploy.update!(position: position, description: fields[:description])
        else
          added << Action.create!(workspace_id: task.workspace_id, task_id: task.id, position: position, **fields).id
        end
      end
      removed.concat(previous.values.map { |action| remove_definition(action) })
      DefinitionChanges.new(added_ids: added, removed_ids: removed)
    end

    # The existing action each input names (FR-211), by input index: an
    # input with an id names that action; then each input with no id takes
    # the first existing action not otherwise matched with the same kind,
    # description and condition, in contract order. The kept deploy is
    # matched by kind alone (kept_deploy), so it is left out here.
    def match(existing, inputs, except: nil)
      pool = existing.excluding(except)
      by_id = pool.index_by(&:id)
      matched = {}
      inputs.each_with_index { |input, index| matched[index] = by_id[input["id"]] if input["id"] && by_id[input["id"]] }
      taken = matched.values
      inputs.each_with_index do |input, index|
        next if input["id"]

        found = pool.find do |action|
          !taken.include?(action) && action.kind == input["kind"] && action.description == input["description"] &&
            action.condition == input["condition"]
        end
        next unless found

        matched[index] = found
        taken << found
      end
      # An agent's action keeps its mark when only its condition changed
      # (FR-211, ADR 0043 decision 4), also when the contract sends it with
      # no id: then an input left unmatched takes the first marked action
      # not otherwise matched with the same kind and description.
      inputs.each_with_index do |input, index|
        next if input["id"] || matched.key?(index)

        found = pool.find do |action|
          !taken.include?(action) && action.has_attribute?(:added_by_seat_id) && action.added_by_seat_id &&
            same?(action, input)
        end
        next unless found

        matched[index] = found
        taken << found
      end
      matched
    end

    # Matching by identity once a mark or a condition may exist; until then
    # the positional matching stays exactly as it was (FR-210: nothing
    # changes while the switch is off). A seat's contract that writes the
    # first actions of a task with none, as an agent's Add task does, also
    # after the switch was turned off, takes it so that they carry the
    # seat's mark; a planner's draft of a task that has actions sends them
    # back as they are and takes the positional path while the switch is off.
    def identity?(existing, inputs, added_by)
      return false unless AgentActions.columns?

      AgentActions.enabled? || existing.any? { |action| action.added_by_seat_id || action.condition } ||
        (added_by.present? && existing.empty? && inputs.any?)
    end

    # FR-211: a matched action keeps its row, state and mark, at its new
    # position and with the condition sent, unless the contract changed its
    # kind or description: then it is removed, and the action sent is new
    # and the writer's. Every existing action no input matched is removed.
    def by_identity(task, existing, inputs, added_by)
      deploy = kept_deploy(task, existing, inputs)
      kept = match(existing, inputs, except: deploy).select { |index, action| same?(action, inputs[index]) }
      removed = existing.excluding(deploy, *kept.values).map { |action| remove_definition(action) }
      # Out of the way of the positions written below (unique per task).
      [ deploy, *kept.values ].compact.each { |action| action.update!(position: -action.position) }
      added = []
      inputs.each_with_index do |input, index|
        position = index + 1
        if (old = kept[index])
          old.update!(position: position, condition: input["condition"])
        elsif deploy && input["kind"] == HostedApps::DEPLOY
          deploy.update!(position: position, description: input["description"])
        else
          added << Action.create!(workspace_id: task.workspace_id, task_id: task.id, position: position,
            kind: input["kind"], description: input["description"], condition: input["condition"],
            added_by_seat_id: added_by).id
        end
      end
      DefinitionChanges.new(added_ids: added, removed_ids: removed)
    end

    def same?(action, input) = action.kind == input["kind"] && action.description == input["description"]

    # The task's Deploy a live app that keeps its row, when the new
    # contract still has a deploy, or nil: an open one, or a waived one,
    # whose teardown may be queued, failed or done. A waived deploy keeps
    # its state too: its teardown's result and Try again still name it
    # (FR-187), and once its app is removed the hosting service refuses
    # the task's next push grant (app_removed), so a fresh deploy in its
    # place could never run.
    def kept_deploy(_task, existing, inputs)
      return unless Array(inputs).any? { |input| input.to_h.symbolize_keys[:kind] == HostedApps::DEPLOY }

      existing.find { |action| HostedApps.deploy?(action) && !%w[revoked done].include?(action.state) }
    end

    # Letting the failed gate that stopped Deploy a live app through clears
    # that gate only: the deploy is requested again and waits for the
    # owner's approval of the image shown, since only that approval binds
    # its digest (FR-176).
    def request_again(ctx, action, rule_check:)
      move(ctx, action, "action.requested", command: "override_check", cause_id: RuleChecks.last_overridden(rule_check)&.id)
    end

    def for_task(task)
      Action.where(workspace_id: task.workspace_id, task_id: task.id).order(:position)
    end

    # The passing review requests every contracted action but Deploy a
    # live app, which waits for its image instead (FR-174).
    def request_all(ctx, task)
      eligible(for_task(task), "action.requested").where.not(kind: HostedApps::DEPLOY).map do |action|
        move(ctx, action, "action.requested", task: task, command: "pass_review")
        action
      end
    end

    # Deploy a live app enters awaiting_build at the passing review (FR-174).
    def build_all(ctx, task)
      eligible(for_task(task), "action.build_requested").where(kind: HostedApps::DEPLOY).map do |action|
        move(ctx, action, "action.build_requested", task: task)
        action
      end
    end

    # Record image digest: the digest the approval will bind, then the
    # request (FR-174).
    def record_image(ctx, action, image_digest:, snapshot_hash:)
      task = task_of(action)
      action.update!(image_digest: image_digest)
      ctx.emit("action.image_recorded", task: task, subject: action,
        payload: { image_digest: image_digest, snapshot_hash: snapshot_hash })
      move(ctx, action, "action.requested", task: task, command: "record_image_digest")
    end

    def allows?(action, command)
      transitions.any? { |row| row.fetch("from").include?(action.state) && row.fetch("commands").include?(command) }
    end

    def approve(ctx, action, by:, rule_check: nil)
      task = task_of(action)
      command = rule_check ? "override_check" : "approve_action"
      change = transition!(action, "action.approved", command)
      job = approval_job_check(ctx, action) && ctx.request.params["job_id"]
      action.update!(state: change.fetch("to"), approved_by_kind: by.first, approved_by_id: by.last, approval_job_id: job)
      ignored = rule_check ? holds_for(action, "action_stopped") : owner_approval_holds(action)
      lease = Finishing.prepare_lease(ctx, task, except_holds: ignored)
      event = ctx.emit("action.approved", task: task, subject: action, actor_kind: by.first, actor_id: by.last,
        cause_id: (RuleChecks.last_overridden(rule_check)&.id if rule_check),
        payload: { lease_seat_id: lease&.id, image_digest: (action.image_digest if HostedApps.deploy?(action)) })
      Finishing.place_lease(ctx, task, lease, cause: event)
      event
    end

    def stop(ctx, action, by:, rule_check: nil, approval_job_id: nil)
      task = task_of(action)
      command = rule_check ? "request_action" : (ctx.request.command == "overturn_approval" ? "overturn_approval" : "stop_action")
      fields = approval_job_id ? { approval_job_id: approval_job_id } : {}
      event = move(ctx, action, "action.stopped", command: command, task: task, actor_kind: by.first, actor_id: by.last, fields: fields,
        cause_id: (RuleChecks.last_finished(rule_check)&.id if rule_check), payload: { overturned: command == "overturn_approval" })
      # A gate can stop the action while other gates still run. Their
      # results are needed before the owner can override the failed gate.
      withdraw_checks(ctx, action, task) unless rule_check
      holds_for(action, "check_error").each { |hold| Holds.close(ctx, hold: hold, task: task) }
      owner_approval_holds(action).each { |hold| Holds.close(ctx, hold: hold, task: task, choice: "stop") }
      Holds.open(ctx, task: task, reason: "action_stopped", cause_id: event.id, actor_kind: by.first, actor_id: by.last,
        rule_id: rule_check&.rule_id, rule_check_id: rule_check&.id, action_id: action.id,
        facts: { action_id: action.id, rule_check_id: rule_check&.id, any_action_started: any_started?(task) })
      event
    end

    # The builder's start, or the helper's of a deploy with its push grant,
    # which the receipt must name (FR-177, FR-178).
    def start(ctx, action, grant_id: nil, evidence: nil)
      fields = HostedApps.deploy?(action) ? { grant_id: grant_id } : {}
      fields[:start_evidence] = evidence if evidence
      move(ctx, action, "action.started", command: "start_action", fields: fields, payload: { grant_id: grant_id })
    end

    def report_done(ctx, action, command: "report_action_done", fields: {})
      move(ctx, action, "action.reported_done", command: command, fields: fields)
    end
    def mark_done(ctx, action) = move(ctx, action, "action.marked_done")

    def waive(ctx, action)
      task = task_of(action)
      change = transition!(action, "action.waived", "waive_action")
      action.update!(state: change.fetch("to"))
      ignored = holds_for(action, "action_stopped") + owner_approval_holds(action) + unconfirmed_holds(action) +
        action_check_error_holds(action)
      lease = Finishing.prepare_lease(ctx, task, except_holds: ignored)
      event = ctx.emit("action.waived", task: task, subject: action, payload: { lease_seat_id: lease&.id })
      Finishing.place_lease(ctx, task, lease, cause: event)
      withdraw_checks(ctx, action, task)
      event
    end

    def withdraw_open(ctx, task, replacement_id: nil)
      stopped = stopped_after_start(task.workspace_id, task.id).select(:id)
      eligible(for_task(task), "action.withdrawn").where.not(id: stopped).each do |action|
        next if action.state == "started" && action.id != replacement_id

        move(ctx, action, "action.withdrawn", task: task,
          fields: { approved_by_kind: nil, approved_by_id: nil, approval_job_id: nil })
        withdraw_checks(ctx, action, task)
      end
    end

    def revoke_open(ctx, task)
      eligible(for_task(task), "action.revoked").each { |action| move(ctx, action, "action.revoked", task: task) }
    end

    def record_overturn(ctx, action)
      raise ArgumentError, "only a completed approval may be recorded" unless action.state == "done"

      ctx.emit("action.overturn_recorded", task: task_of(action), subject: action, payload: {})
    end

    def grant_lease(ctx, action, task)
      seat = Finishing.prepare_lease(ctx, task)
      return unless seat

      event = ctx.emit("action.lease_granted", task: task, subject: action, payload: { lease_seat_id: seat.id },
        actor_kind: "app", actor_id: nil)
      Finishing.place_lease(ctx, task, seat, cause: event)
      event
    end

    def approvals_complete?(task, except: nil)
      !for_task(task).where.not(id: except&.id).where.not(state: OPEN + RESOLVED).exists?
    end

    # The one decision whether a task has an action left (ADR 0015): one
    # that is not done or waived. A task with none left is Done.
    def all_resolved?(task) = !unresolved(task.workspace_id, task.id).exists?

    # Whether action is the task's only action left: once it is done or
    # waived, the task is Done.
    def last_open?(action) = !unresolved(action.workspace_id, action.task_id).where.not(id: action.id).exists?

    def unresolved(workspace_id, task_id) = Action.where(workspace_id: workspace_id, task_id: task_id).where.not(state: RESOLVED)

    # Overturn changes an action to stopped even if it has already begun.
    # Its start remains binding across review rounds until the owner settles it.
    def stopped_after_start(workspace_id, task_ids)
      starts = Event.where(workspace_id: workspace_id, task_id: task_ids, type: "action.started").select(:subject_id)
      Action.where(workspace_id: workspace_id, task_id: task_ids, state: "stopped", id: starts).where.not(kind: HostedApps::DEPLOY)
    end

    def any_started?(task)
      for_task(task).where(state: %w[started done]).exists? || stopped_after_start(task.workspace_id, task.id).exists? ||
        Event.where(workspace_id: task.workspace_id, task_id: task.id, round: task.round,
          type: %w[action.started action.reported_done action.marked_done]).exists?
    end

    # The first approved or started action a builder carries out: never
    # Deploy a live app, which only the helper carries out (FR-179).
    def first_approved_open(task) = for_task(task).where(state: OPEN).where.not(kind: HostedApps::DEPLOY).first

    def owner_approval_holds(action) = holds_for(action, "owner_approval")

    def action_check_error_holds(action)
      Hold.where(workspace_id: action.workspace_id, task_id: action.task_id, reason: "check_error", closed_at: nil,
        rule_check_id: action_checks(action).select(:id)).order(:opened_at, :id).to_a
    end

    def holds_for(action, reason)
      holds = Hold.where(workspace_id: action.workspace_id, task_id: action.task_id, reason: reason, closed_at: nil)
      holds.order(:opened_at, :id).select do |hold|
        hold.action_id == action.id || (hold.action_id.nil? &&
          InboxItem.where(hold_id: hold.id, state: "open").any? { |item| item.facts["action_id"] == action.id })
      end
    end

    def unconfirmed_holds(action)
      Hold.where(workspace_id: action.workspace_id, task_id: action.task_id, reason: "action_unconfirmed", closed_at: nil)
        .select do |hold|
          InboxItem.where(hold_id: hold.id, state: "open").any? { |item| Array(item.facts["action_ids"]).include?(action.id) }
        end
    end

    def approval_job_check(ctx, action)
      id = ctx.request.params["job_id"]
      return unless id
      return unless ctx.events.any? do |event|
        event.type == "job.finished" && event.subject_id == id && event.actor_id == ctx.request.caller_id &&
          event.command_id == ctx.request.key
      end

      job = Job.find_by(id: id, workspace_id: action.workspace_id, task_id: action.task_id, kind: "approval",
        state: "finished", claimed_by_seat_id: ctx.request.caller_id)
      return unless job

      check = action_checks(action).find_by(id: job.target_id, result: "applied")
      check if check && RuleCheckAttempt.exists?(rule_check_id: check.id, job_id: job.id)
    end

    def withdraw_checks(ctx, action, task)
      checks = action_checks(action).where(round: task.round, overridden_at: nil)
      # An errored approval has already passed the decision to the owner.
      errored_gates = checks.where(result: "error", rule_version_id: RuleVersion.where(kind: "gate").select(:id))
      checks.where(result: nil).or(errored_gates).order(:created_at, :id).each do |check|
        job = RuleChecks.open_job(check)
        Jobs.withdraw(ctx, job) if job
        RuleChecks.withdraw(ctx, check)
      end
    end

    def action_checks(action)
      RuleCheck.where(workspace_id: action.workspace_id, task_id: action.task_id, subject_kind: "action", subject_id: action.id)
    end

    def task_of(action) = Task.find_by!(workspace_id: action.workspace_id, id: action.task_id)

    def transitions = Contract.state_machine.fetch("action_machine").fetch("transitions")

    def eligible(scope, event)
      scope.where(state: transitions.select { |row| row.fetch("event") == event }.flat_map { |row| row.fetch("from") })
    end

    def transition!(action, event, command)
      transitions.find do |row|
        row.fetch("event") == event && row.fetch("from").include?(action.state) &&
          (!command || row.fetch("commands").include?(command))
      end || raise(ArgumentError, "action cannot move from #{action.state} by #{event}")
    end

    def move(ctx, action, event, command: nil, task: task_of(action), fields: {}, payload: {}, **as)
      row = transition!(action, event, command)
      action.update!(state: row.fetch("to"), **fields)
      ctx.emit(event, task: task, subject: action, payload: payload, **as)
    end

    def remove_definition(action)
      Hold.where(action_id: action.id).where.not(closed_at: nil).update_all(action_id: nil)
      action.destroy!.id
    end

    private_class_method :transitions, :eligible, :transition!, :move, :remove_definition, :task_of, :unconfirmed_holds,
      :kept_deploy, :identity?, :by_identity, :same?, :unresolved
  end
end
