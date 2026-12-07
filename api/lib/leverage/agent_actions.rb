module Leverage
  # Outward actions an agent adds (FR-210 to FR-212, ADR 0043, proposed).
  #
  # Everything new sits behind one switch the API reads from its own
  # environment, on only at exactly "true", as HostedApps.renames_enabled?
  # reads its own. No command, workspace setting or file the Mac app writes
  # sets it. While it is off an agent's Add task that names actions, a
  # new or changed condition, an action id or condition on a task that has
  # neither, and turning Add outward actions on are refused invalid, as
  # before the switch existed; no origin is recorded, review.assign
  # excludes no one more, a start needs no evidence, and the agents' tools
  # and the owner's reads carry none of the new fields for a task that has
  # none. What was added while it was on stays in force: an agent's action
  # keeps its mark and waits for the owner, and a condition is still shown.
  module AgentActions
    SWITCH = "LEVERAGE_AGENT_ACTIONS_ENABLED".freeze
    # The kinds an agent may add (FR-211); Pay, Delete and Deploy a live
    # app stay the owner's.
    AGENT_KINDS = %w[publish send].freeze
    # FR-212: the fixed words under the condition on the Approval item.
    CONDITION_NOTE = "Leverage does not check this condition. The builder checks it only after you approve, " \
                     "just before it starts the action, and its evidence then appears on the task page. " \
                     "To make a merge wait for CI, use your code host's branch protection.".freeze

    module_function

    # On only at exactly "true", and only on a database that has this
    # build's columns: before its migration the server behaves as with the
    # switch off, and refuses cleanly instead of failing on a column.
    def enabled? = ENV.fetch(SWITCH, nil) == "true" && columns?

    # The action was written by a seat's Add task (FR-211). An action read
    # without the column, on a database that has it, is refused rather
    # than read as the owner's: it fails closed.
    def agent_added?(action)
      return false if action.nil?
      return action.added_by_seat_id.present? if action.has_attribute?(:added_by_seat_id)
      raise ArgumentError, "The action was read without added_by_seat_id." if columns?

      false
    end

    # Whether this database has the columns of FR-211 and FR-212. Today's
    # code also runs against an earlier build's database before its
    # migrations, as the import of a beta workspace does, where an action
    # has none of them and so none of what they record.
    def columns? = Action.column_names.include?("added_by_seat_id")

    # FR-211, FR-212: whether a contract's actions would remove, re-create,
    # re-describe or re-condition an action an agent added, or add a new
    # action of the same kind and description beside it. A
    # recommendation may not suggest that, as it may not suggest letting
    # such an action's failed check through: each would change what the
    # owner alone approves, and the copy would be the owner's, open to the
    # approval policy. Only the owner's own form changes it.
    def touches_marked?(task, inputs)
      marked = columns? ? Actions.for_task(task).where.not(added_by_seat_id: nil).to_a : []
      return false if marked.empty?
      return true unless inputs.is_a?(Array)

      inputs = normalize(inputs)
      matched = Actions.match(Actions.for_task(task).to_a, inputs)
      kept = matched.select { |index, action| same_action?(action, inputs[index]) }
      return true unless (marked - kept.values).empty?

      added = inputs.each_index.reject { |index| kept.key?(index) }.map { |index| inputs[index] }
      added.any? { |input| marked.any? { |action| same_definition?(action, input) } }
    end

    def same_action?(action, input) = same_definition?(action, input) && action.condition == input["condition"]

    def same_definition?(action, input) = action.kind == input["kind"] && action.description == input["description"]

    # Whether an action of the task has an agent's mark or a condition.
    def marked?(task)
      columns? && Action.where(workspace_id: task.workspace_id, task_id: task.id)
        .where("added_by_seat_id IS NOT NULL OR condition IS NOT NULL").exists?
    end

    def condition_of(action) =(action.condition if action.has_attribute?(:condition))

    # Only the owner approves it: Deploy a live app (FR-176) and an action
    # an agent added (FR-212). No approval policy runs for it, no
    # recommendation job is queued for its item, and a seat's approval of it
    # is refused.
    def owner_only?(action) = action.present? && (HostedApps.deploy?(action) || agent_added?(action))

    # Validates the actions of a contract before anything is written
    # (FR-210, FR-211). task is nil for an Add task, which names no
    # existing action; agent is true for an agent's Add task.
    #
    # Raises Transitions::Invalid.
    def check_inputs!(task, inputs, agent: false)
      inputs = normalize(inputs)
      if !columns? && (agent || inputs.any? { |input| input["id"] || input["condition"] })
        # A database before this build's migration has nowhere to keep a
        # mark, an id's identity or a condition: refuse, never drop them.
        invalid!("This server's database has not been migrated for outward actions an agent adds or conditions yet.")
      end
      if !enabled? && inputs.any? { |input| input.key?("id") || input.key?("condition") } && !(task && marked?(task))
        # FR-210: as before the switch existed, an action input takes
        # neither, unless the task kept a mark or a condition from while it
        # was on, which the owner's contract form sends back.
        invalid!("Action ids and conditions are off on this server.")
      end
      ids = inputs.filter_map { |input| input["id"] }
      invalid!("An action you add has no id.") if ids.any? && (task.nil? || agent)
      invalid!("An action is named twice.") if ids.uniq.size != ids.size
      known = task ? Action.where(workspace_id: task.workspace_id, task_id: task.id, id: ids).pluck(:id) : []
      invalid!("An action id names no action of this task.") unless (ids - known).empty?
      if inputs.any? { |input| input["condition"] && input["kind"] == HostedApps::DEPLOY }
        invalid!("Deploy a live app takes no condition.")
      end
      if agent && inputs.any? { |input| !AGENT_KINDS.include?(input["kind"]) }
        invalid!("An agent may add Publish and Send actions only.")
      end
      return if enabled? || inputs.none? { |input| input["condition"] }

      existing = task && columns? ? Actions.for_task(task).to_a : []
      matched = Actions.match(existing, inputs)
      inputs.each_with_index do |input, index|
        next unless input["condition"] && matched[index]&.condition != input["condition"]

        invalid!("Conditions on outward actions are off on this server: an existing condition may be kept or removed, " \
                 "but not added or changed.")
      end
    end

    # The seat that writes new actions in this contract: the seat of an
    # agent's Add task, also when its contract completes after a pending
    # check, after the switch was turned off, so its actions never become
    # the owner's. A planner's draft sends every action back with its id
    # and so adds none. nil for the owner.
    def added_by(ctx)
      ctx.actor.last if ctx.actor.first == "seat"
    end

    # FR-211: the task an agent's task was added from, while the switch is
    # on: the task of the seat's held work, else of its latest task or
    # review claim, as the Add task limits read it, or none.
    def origin_task_id(seat, work)
      return unless enabled?
      return AgentTasks.task_of(work)&.id if work

      Event.where(workspace_id: seat.workspace_id, actor_kind: "seat", actor_id: seat.id, type: AgentTasks::CLAIMS)
        .order(seq: :desc).pick(:task_id)
    end

    # FR-211: beyond past holders, the seat that added the task and the
    # seats that added or held the task it was added from do not review
    # it, while the switch is on. Held is as review.assign reads it for the
    # task itself: a builder grant (task.claimed) naming the seat.
    #
    # Returns a relation of the ids of the tasks the seat may not review.
    def review_excluded_task_ids(seat)
      tasks = Task.where(workspace_id: seat.workspace_id)
      created = AgentTasks.creations(seat.workspace_id).where(actor_id: seat.id).select(:task_id)
      tasks.where(id: created).or(tasks.where(added_from_task_id: created))
        .or(tasks.where(added_from_task_id: Eligibility.built_by(seat))).select(:id)
    end

    def review_excluded?(seat, task_id)
      enabled? && Task.where(id: review_excluded_task_ids(seat)).exists?(id: task_id)
    end

    # The evidence a builder's start sends (FR-212): required for an action
    # with a condition while the switch is on, refused as criterion
    # evidence is when it carries sign-in details. While the switch is off
    # the join instructions do not ask for it, so a start without it is
    # accepted, as before the switch existed. Returns the evidence to
    # store, or nil.
    #
    # Raises Transitions::Invalid.
    def start_evidence!(action, evidence)
      return unless evidence || (enabled? && condition_of(action).present?)

      unless evidence.is_a?(Hash) && %w[link note].include?(evidence["kind"]) && evidence["value"].is_a?(String) &&
          evidence["value"].strip.present?
        invalid!("This action has a condition: send the evidence that it holds with its start.")
      end
      problem = LinkRules.evidence_problem(evidence["kind"], evidence["value"])
      invalid!(problem) if problem
      evidence.slice("kind", "value")
    end

    # The fields an action read gains (FR-211, FR-212), each present only
    # when the action has it, so that a task with none reads as before.
    def read_fields(action)
      return {} unless action.has_attribute?(:added_by_seat_id)

      { "condition" => action.condition, "added_by_seat_id" => action.added_by_seat_id,
        "start_evidence" => action.start_evidence&.slice("kind", "value") }.compact
    end

    # The Approval item's detail for an action an agent added or one with
    # a condition (FR-211, FR-212): who added it, the condition and the
    # fixed words under it. nil for any other action.
    def approval_detail(action, seat_name: nil)
      lines = []
      lines << "Added by #{seat_name.presence || "an agent"}. Only you can approve it." if agent_added?(action)
      lines.push("Condition: #{condition_of(action)}", CONDITION_NOTE) if condition_of(action).present?
      lines.join("\n") if lines.any?
    end

    # String keys, and a condition trimmed as the contract form trims it, so
    # that a condition sent back unchanged with spaces around it is the
    # same condition and a blank one is none.
    def normalize(inputs)
      Array(inputs).map do |input|
        input = input.to_h.stringify_keys
        input["condition"] = input["condition"].strip.presence if input["condition"].is_a?(String)
        input
      end
    end

    def invalid!(reason) = raise(Transitions::Invalid, reason)

    private_class_method :invalid!, :same_action?, :same_definition?
  end
end
