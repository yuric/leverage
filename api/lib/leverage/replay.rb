require "bigdecimal"
require "set"

module Leverage
  # The replay (PRD "What the replay test rebuilds" and test 1; DB-43,
  # DB-44; milestone 2 plan §2.1): projects a workspace's log into the
  # replay columns and lists where the tables disagree with it.
  #
  # The replay columns, and nothing else:
  #
  #   tasks         state, round, holder, builder, minimum strength rank,
  #                 contract version
  #   criteria      state       reviews  verdict
  #   actions       state, image_digest (action.image_recorded) and
  #                 grant_id (the last action.started's), Hosted apps
  #   comments      retained ids, task, author, and creation time
  #   seats         automatic restart count
  #   inbox_items   state and subject of restart, claim eligibility and reclaim
  #                 wait items, and the former builder and wait at opening
  #   holds         the open set with reasons
  #   rule_checks   result, and override (who and when)
  #   rules         enabled and current version
  #   projects      paused and spent, and which one is the Imaginarium project
  #                 (the workspace's imaginarium_project_id, from
  #                 project.created's imaginarium; none reads as false)
  #   task_steps    every row
  #
  # Restart attempts come from the seat's queued and reset events. A work
  # event names the cause of a reset, and only the reset changes the count.
  #
  # Holder rules (L781, DB-43): set by task.claimed, and by any event whose
  # payload names lease_seat_id (a failed review's fresh lease, Offer task
  # again); cleared by task.submitted, task.released, task.lease_expired,
  # task.returned, task.cancelled and task.done. A provisional claim (RE-5)
  # sets the holder with the check.queued of its task.before_claim
  # blocking check (claimant_seat_id) and clears it when the last of its
  # blocking checks still running has its result and one of them failed or
  # erred, or every one
  # was withdrawn (a rule turned off leaves the claim waiting on its other
  # checks, L379; the engine decides only then), and with a hold.opened on
  # the task, while the task is still Ready. When its last blocking check
  # passes, the claim completes in that same command (task.claimed, at the
  # same at); a command that ends without it refused the claim because the
  # seat may no longer claim (HD-4: paused, removed, or its login limited
  # or signed out while the claim waited; milestone 4 review, finding 7),
  # and the claim lapsed with no event of its own, so the holder is
  # cleared at the next command's first event, or at the end of the log.
  # The builder is set by task.claimed and a fresh lease on owner rework,
  # and cleared when the task returns to Ready or Backlog or is cancelled. The minimum strength rank and the contract version are set
  # by task.contract_changed, which carries both (the rank is null for
  # none); task.reassigned sets the rank on escalation.
  #
  # task_steps are rebuilt by driving the step tracker (Steps.on_event)
  # over the log in seq order, inside a transaction that is rolled back:
  # the tracker reads only the log, the task's open step and its criteria's
  # kinds, so the rows it gives are the log's. That proves the rows were
  # written from the log and nothing else; that the tracker's rules are the
  # PRD's is proven by the golden traces and the step partition test.
  #
  # The log does not carry everything the PRD's list names. Inputs that
  # are not replay columns are read from the rows, as the tracker reads
  # them: a criterion's kind (which criterion a passed review passes).
  #
  # Rules (milestone 4): rule.created sets enabled and the current version
  # (version 1), rule.changed and rule.reverted the current version,
  # rule.enabled and rule.disabled the switch; rule.removed changes no
  # replay column. Rule checks: a hold.opened that names a check makes its
  # row when nothing has (DB-49); a check.queued makes the row, or runs it
  # again (DB-25: the result goes back to none); check.finished sets the
  # result (an app check's row is made by it, as it has no check.queued);
  # check.overridden sets who and when, from its actor and its time (the
  # command's at, which RuleChecks.override stores). Job events change no
  # replay column.
  #
  # Action definitions come from task.created and task.contract_changed.
  # Their states follow the action machine in the contract.
  module Replay
    # An event that changes a replay column and that the replay does not
    # yet project.
    class Unsupported < StandardError; end

    TASK_COLUMNS = %w[state round holder_seat_id builder_seat_id delegate_seat_id minimum_strength_rank contract_version imaginarium_entry_id].freeze
    STEP_COLUMNS = %w[
      task_id round kind step_class subject_kind subject_id seat_id cause_kind cause_rule_id opened_at closed_at
      opening_event_id closing_event_id
    ].freeze
    ACTION_NOTES = %w[action.lease_granted action.overturn_recorded].freeze
    ACTION_COLUMNS = %w[state image_digest grant_id].freeze
    NO_ACTION = { "image_digest" => nil, "grant_id" => nil }.freeze
    CLAIM_HOOK = "task.before_claim".freeze
    LEASE_FIELD = "lease_seat_id".freeze
    # Projection keys that are not replay columns.
    INTERNAL = %w[provisional provisional_failed claim_settled_at].freeze
    # A provisional claim becomes the claim, or ends with the holder.
    ENDS_PROVISIONAL = %w[task.claimed task.released task.cancelled].freeze
    CLAIM_ITEMS = [ ClaimRefusals::ITEM, ReviewerEligibility::ITEM ].freeze
    BATCH = 1_000

    module_function

    # Every disagreement between the tables and the log of a workspace, as
    # lines ("tasks <id> round: the log says 1, the table says 7"); empty
    # when the log rebuilds every replay column. Runs in one snapshot of
    # the database (repeatable read when no transaction is open) and
    # changes nothing.
    def diff(workspace_id)
      snapshot do
        compare(project(workspace_id), tables(workspace_id)) +
          compare_steps(rebuilt_steps(workspace_id), table_steps(workspace_id))
      end
    end

    # The replay columns as the log gives them, task_steps aside: a Hash of
    # table name (Symbol) to { id => { column => value } }.
    def project(workspace_id)
      projection = { bindings: {}, tasks: {}, criteria: {}, reviews: {}, actions: {}, holds: {}, rule_checks: {}, rules: {}, projects: {},
        seats: {}, inbox_items: {}, chat_messages: {}, mentions: {}, mention_attempts: {}, task_tags: {},
        tag_release_exclusions: {}, task_labels: {}, seat_capabilities: {}, access_responses: {}, added_seats: {},
        comments: Hash.new { |tasks, id| tasks[id] = {} } }
      review_criteria = Criterion.where(workspace_id: workspace_id, kind: "review", removed_at: nil).pluck(:task_id, :id)
        .group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      settled = {}
      deploys = Action.where(workspace_id: workspace_id, kind: HostedApps::DEPLOY).pluck(:id).to_set
      each_event(workspace_id) do |event|
        lapse_unclaimed(projection, settled, event.at)
        apply(projection, event, review_criteria, deploys)
        settled[event.task_id] = true if projection[:tasks][event.task_id]&.key?("claim_settled_at")
      end
      lapse_unclaimed(projection, settled, nil)
      projection[:comments] = projection.fetch(:comments).values.reduce({}, :merge!)
      projection.delete(:task_actions)
      projection
    end

    # One task's holder as its log gives it by the holder rules above, from
    # the task's events in seq order (events) up to a command that starts
    # at at: what Eligibility reads as the holder when the owner cancelled
    # (L207). Only the parts of apply that move the holder run: the task's
    # columns (move), its claim checks (check), a hold that lapses a
    # provisional claim, its actions (builder_part_done), and a settled
    # claim with no task.claimed (lapse_unclaimed). deploys - the ids of
    # the task's Deploy a live app actions.
    def task_holder(events, at:, deploys:)
      projection = { tasks: {}, actions: {}, rule_checks: {}, holds: {} }
      settled = {}
      task = nil
      events.each do |event|
        lapse_unclaimed(projection, settled, event.at)
        project_actions(projection[:actions], event, task_actions(projection))
        payload = event.payload || {}
        case event.type
        when "task.created"
          task = projection[:tasks][event.task_id] = { "state" => StoredEvents.task_state(payload.fetch("state")),
            "round" => 0, "holder_seat_id" => nil, "builder_seat_id" => nil }
          next
        when /\Acheck\./ then check(projection, event, payload, task)
        when "hold.opened" then lapse(task)
        end
        next unless task

        move(task, event, payload)
        builder_part_done(projection, task, event, deploys)
        settled[event.task_id] = true if task.key?("claim_settled_at")
      end
      lapse_unclaimed(projection, settled, at)
      task&.fetch("holder_seat_id")
    end

    # The provisional claims whose blocking checks all passed in a command
    # (at) that wrote no task.claimed: they lapsed, refused for the seat
    # (HD-4). Asked before each event of a later command, and at the end.
    def lapse_unclaimed(projection, settled, at)
      settled.keys.each do |task_id|
        task = projection[:tasks][task_id]
        settled_at = task&.[]("claim_settled_at")
        next settled.delete(task_id) if settled_at.nil?
        next if at && settled_at == at

        task.delete("claim_settled_at")
        settled.delete(task_id)
        lapse(task)
      end
    end

    # The same columns, read from the tables.
    def tables(workspace_id)
      scope = ->(model) { model.where(workspace_id: workspace_id) }
      {
        bindings: rows(scope.call(User).where(id: Event.where(workspace_id: workspace_id, type: "workspace.hosted_account_bound")
          .select(:actor_id)), %w[hosted_account_id]),
        tasks: rows(scope.call(Task), TASK_COLUMNS),
        criteria: rows(scope.call(Criterion), %w[state]),
        reviews: rows(scope.call(Review), %w[verdict]),
        comments: rows(scope.call(Comment).with_content, %w[task_id author_kind author_seat_id created_at]),
        chat_messages: rows(scope.call(ChatMessage).where(deleted_at: nil), %w[author_kind author_seat_id created_at]),
        mentions: rows(scope.call(Mention), %w[state rearm_required]),
        mention_attempts: rows(scope.call(MentionAttempt), %w[mention_id ending credential_id run_ceiling_reached]),
        task_tags: rows(scope.call(TaskTag).where(removed_at: nil), %w[task_id kind state revision]),
        tag_release_exclusions: scope.call(TagReleaseExclusion).pluck(:task_id, :seat_id, :tag_revisions).to_h do |task_id, seat_id, revisions|
          [ [ task_id, seat_id ], { "tag_revisions" => revisions } ]
        end,
        task_labels: scope.call(TaskLabel).pluck(:task_id, :label_id).index_with { {} },
        seat_capabilities: scope.call(SeatCapability).pluck(:seat_id, :capability).index_with { {} },
        # FR-208 (proposed): the seat that added a seat is seat.connected's
        # actor.
        added_seats: AgentManagement.links? ? rows(scope.call(Seat).where.not(added_by_seat_id: nil), %w[added_by_seat_id]) : {},
        access_responses: rows(scope.call(AccessResponse), %w[read_at]),
        actions: rows(scope.call(Action), ACTION_COLUMNS),
        seats: rows(scope.call(Seat).where("run_restart_attempts > 0"), %w[run_restart_attempts]),
        inbox_items: rows(scope.call(InboxItem).where(kind: SeatRestarts::ITEM), %w[about_kind about_id state])
          .merge(rows(scope.call(InboxItem).where(kind: ReclaimWait::ITEM), %w[about_kind about_id state facts]))
          .merge(rows(scope.call(InboxItem).where(kind: CLAIM_ITEMS), %w[kind about_kind about_id state])),
        holds: rows(scope.call(Hold).where(closed_at: nil), %w[reason]),
        rule_checks: rows(scope.call(RuleCheck), %w[result overridden_by_user_id overridden_at]),
        rules: rows(scope.call(Rule), %w[enabled current_version]),
        projects: project_rows(workspace_id, scope.call(Project))
      }
    end

    def project_rows(workspace_id, projects)
      imaginarium_id = Workspace.where(id: workspace_id).pick(:imaginarium_project_id)
      rows(projects, %w[paused spent]).to_h do |id, row|
        [ id, row.merge("spent" => BigDecimal(row.fetch("spent").to_s), "imaginarium" => id == imaginarium_id) ]
      end
    end

    # --- projecting one event ----------------------------------------------

    def apply(projection, event, review_criteria, deploys = Set.new)
      project_directing(projection, event)
      project_actions(projection.fetch(:actions), event, task_actions(projection))
      payload = event.payload || {}
      task = projection[:tasks][event.task_id]
      case event.type
      when "workspace.hosted_account_bound"
        projection[:bindings][payload.fetch("user_id")] = { "hosted_account_id" => payload.fetch("hosted_account_id") }
      when "task.created"
        task = { "state" => StoredEvents.task_state(payload.fetch("state")), "round" => 0,
          "holder_seat_id" => nil, "builder_seat_id" => nil, "delegate_seat_id" => nil, "minimum_strength_rank" => nil, "contract_version" => 0 }
        task["imaginarium_entry_id"] = payload["imaginarium_entry"] if payload.key?("imaginarium_entry")
        projection[:tasks][event.task_id] = task
        payload.fetch("added_criterion_ids", []).each { |id| projection[:criteria][id] = { "state" => "open" } }
        return
      when /\Arule\./ then return rule(projection, event, payload)
      when /\Acheck\./ then return check(projection, event, payload, task)
      when "comment.added"
        projection[:comments][event.task_id][event.subject_id] = {
          "task_id" => payload.fetch("task_id"), "author_kind" => event.actor_kind,
          "author_seat_id" => payload.fetch("author_seat_id"), "created_at" => event.at
        }
      when "content.deleted"
        projection[:comments].delete(event.task_id) if event.task_id
      when "seat.connected"
        projection[:added_seats][event.subject_id] = { "added_by_seat_id" => event.actor_id } if event.actor_kind == "seat"
      when "seat.run_restart_queued"
        seat = (projection[:seats][event.subject_id] ||= { "run_restart_attempts" => 0 })
        seat["run_restart_attempts"] += 1
      when "seat.run_restart_reset"
        projection[:seats].delete(event.subject_id)
      when "seat.run_restart_exhausted"
        projection[:inbox_items][payload.fetch("inbox_item_id")] = {
          "about_kind" => "seat", "about_id" => event.subject_id, "state" => "open"
        }
      when "inbox.opened"
        if payload["kind"] == ReclaimWait::ITEM
          expiry = Event.find_by(id: event.cause_id, workspace_id: event.workspace_id, task_id: event.task_id,
            type: "task.lease_expired")
          facts = ReclaimWait.facts_for(expiry, at: event.at) if expiry
          projection[:inbox_items][event.subject_id] = {
            "about_kind" => "task", "about_id" => event.task_id, "state" => "open", "facts" => facts
          }
        elsif CLAIM_ITEMS.include?(payload["kind"])
          projection[:inbox_items][event.subject_id] = {
            "kind" => payload["kind"], "about_kind" => "task", "about_id" => event.task_id, "state" => "open"
          }
        end
      when "inbox.resolved"
        item = projection[:inbox_items][event.subject_id]
        item["state"] = "resolved" if item
      when "project.created"
        projection[:projects][event.project_id] = { "paused" => false, "spent" => BigDecimal("0"),
          "imaginarium" => StoredEvents.imaginarium(payload["imaginarium"]) }
      when "project.paused", "project.resumed"
        projection[:projects].fetch(event.project_id)["paused"] = event.type == "project.paused"
      when "cost.reported"
        spend(projection, event, payload)
      when "hold.opened"
        projection[:holds][event.subject_id] = { "reason" => payload.fetch("reason") }
        held_check(projection, payload["rule_check_id"], payload.fetch("reason"))
        lapse(task)
      when "hold.closed"
        projection[:holds].delete(event.subject_id)
      when "criterion.started", "criterion.passed", "criterion.reopened"
        projection[:criteria][event.subject_id] = { "state" => CRITERION_STATES.fetch(event.type) }
      when "task.contract_changed"
        (payload.fetch("added_criterion_ids") + payload.fetch("reset_criterion_ids")).each do |id|
          projection[:criteria][id] = { "state" => "open" }
        end
      when "task.submitted"
        projection[:reviews][event.subject_id] = { "verdict" => nil }
      when "review.passed"
        projection[:reviews][event.subject_id] = { "verdict" => "passed" }
        review_criteria.fetch(event.task_id, []).each { |id| projection[:criteria][id] = { "state" => "passed" } }
      when "review.failed"
        projection[:reviews][event.subject_id] = { "verdict" => "failed" }
      end
      move(task, event, payload) if task
      builder_part_done(projection, task, event, deploys) if task
    end

    # The actions each task's contract names, by task: the ids its
    # task.created and task.contract_changed added and did not remove.
    def task_actions(projection) = (projection[:task_actions] ||= Hash.new { |all, id| all[id] = Set.new })

    # FR-179 (Finishing.finish_builder_part): the action event that leaves
    # the builder no approved action but Deploy a live app, with no action
    # waiting for a decision, ends the builder's lease.
    BUILDER_PART_EVENTS = %w[action.reported_done action.waived action.marked_done].freeze
    OPEN_STATES = %w[approved started].freeze

    def builder_part_done(projection, task, event, deploys)
      return unless BUILDER_PART_EVENTS.include?(event.type) && task["state"] == "finishing" && task["holder_seat_id"]

      actions = projection.fetch(:actions)
      states = task_actions(projection)[event.task_id].filter_map { |id| actions[id] && [ id, actions[id]["state"] ] }
      return unless states.all? { |_id, state| OPEN_STATES.include?(state) || %w[done waived].include?(state) }
      return if states.any? { |id, state| OPEN_STATES.include?(state) && !deploys.include?(id) }
      return unless states.any? { |id, state| OPEN_STATES.include?(state) && deploys.include?(id) }

      task["holder_seat_id"] = nil
    end

    # Project only the identifiers, states and timestamps needed by FR-128,
    # FR-133, FR-138, FR-144 and FR-153. Content can be deleted independently.
    def project_directing(projection, event)
      id = event.subject_id
      task = event.task_id
      payload = event.payload
      case event.type
      when "task.delegated"
        projection[:tasks].fetch(task)["delegate_seat_id"] = payload.fetch("delegate_seat_id")
      when "task.delegation_cleared"
        projection[:tasks].fetch(task)["delegate_seat_id"] = nil
      when "task.offered_again"
        payload.fetch("seat_ids").each { |seat| projection[:tag_release_exclusions].delete([ task, seat ]) }
      when "chat.message_posted"
        projection[:chat_messages][id] = { "author_kind" => event.actor_kind,
          "author_seat_id" => (event.actor_id if event.actor_kind == "seat"), "created_at" => event.at }
      when "chat.message_deleted"
        projection[:chat_messages].delete(id)
      when "mention.created", "mention.rearmed"
        projection[:mentions][id] = { "state" => "waiting", "rearm_required" => false }
      when "mention.started"
        projection[:mentions][id] = { "state" => "started", "rearm_required" => false }
        projection[:mention_attempts][payload.fetch("attempt_id")] = {
          "mention_id" => id, "ending" => nil, "credential_id" => payload["credential_id"], "run_ceiling_reached" => false
        }
      when "cost.reported"
        if event.subject_kind == "mention_attempt" && (attempt = projection[:mention_attempts][id])
          attempt["run_ceiling_reached"] = payload["run_ceiling_reached"] == true
        end
      when "mention.attempt_ended"
        projection[:mention_attempts].fetch(payload.fetch("attempt_id"))["ending"] = payload.fetch("ending")
        mention = projection[:mentions].fetch(id)
        mention.merge!("state" => "waiting", "rearm_required" => true)
      when "mention.replied"
        projection[:mentions][id] = { "state" => "replied", "rearm_required" => false }
        projection[:mention_attempts].fetch(payload["attempt_id"])["ending"] = "replied" if payload["attempt_id"]
      when "mention.withdrawn"
        projection[:mentions][id] = { "state" => "withdrawn", "rearm_required" => false }
      when "seat.capabilities_declared"
        replace_membership(projection[:seat_capabilities], id, payload.fetch("capabilities"))
      when "access.response_saved"
        projection[:access_responses][payload.fetch("response_id")] = { "read_at" => nil }
      when "access.response_read"
        projection[:access_responses].fetch(payload.fetch("response_id"))["read_at"] = event.at
      when "task.labels_changed"
        replace_membership(projection[:task_labels], task, payload.fetch("label_ids"))
      when "label.removed"
        projection[:task_labels].delete_if { |(_, label_id), _| label_id == id }
      when "task.tag_added", "task.tag_changed", "task.tag_resolved", "task.tag_removed"
        project_tag(projection, event)
      when "task.released"
        return unless payload["reason"] == "blocked"

        revisions = payload.fetch("tag_revisions").to_h { |tag| [ tag.fetch("tag_id"), tag.fetch("revision") ] }
        projection[:tag_release_exclusions][[ task, event.actor_id ]] = { "tag_revisions" => revisions }
      end
    end

    def replace_membership(membership, owner, members)
      membership.delete_if { |(id, _), _| id == owner }
      members.each { |member| membership[[ owner, member ]] = {} }
    end

    def project_tag(projection, event)
      tags = projection.fetch(:task_tags)
      id = event.subject_id
      if event.type == "task.tag_removed"
        tags.delete(id)
      else
        tags[id] = event.payload.slice("kind", "state", "revision").merge("task_id" => event.task_id)
      end
      # This event changes only one member of the open Blocked set. Its
      # absence is significant on both sides of the release snapshot.
      current = tags[id]
      open_revision = current["revision"] if current && current["kind"] == "blocked" && current["state"] == "open"
      projection[:tag_release_exclusions].delete_if do |(task_id, _), exclusion|
        task_id == event.task_id && exclusion.fetch("tag_revisions")[id] != open_revision
      end
    end

    # Projects one task's action definitions and states. LogAudit also
    # uses this fold to know which actions still exist when a task ends.
    def project_actions(actions, event, by_task = nil)
      case event.type
      when "task.created", "task.contract_changed"
        event.payload.fetch("removed_action_ids", []).each do |id|
          actions.delete(id)
          by_task&.[](event.task_id)&.delete(id)
        end
        event.payload.fetch("added_action_ids", []).each do |id|
          actions[id] = NO_ACTION.merge("state" => "contracted")
          by_task[event.task_id] << id if by_task
        end
      when "action.image_recorded"
        actions[event.subject_id] = NO_ACTION.merge(actions.fetch(event.subject_id, {}))
          .merge("image_digest" => event.payload.fetch("image_digest"))
      when /\Aaction\./
        return if ACTION_NOTES.include?(event.type)

        state = action_states[event.type]
        raise Unsupported, "the replay does not project #{event.type} (seq #{event.seq})" unless state

        action = NO_ACTION.merge(actions.fetch(event.subject_id, {})).merge("state" => state)
        action["grant_id"] = event.payload["grant_id"] if event.type == "action.started" && event.payload.key?("grant_id")
        actions[event.subject_id] = action
      end
    end

    def action_states
      @action_states ||= Contract.state_machine.fetch("action_machine").fetch("transitions")
        .to_h { |row| [ row.fetch("event"), row.fetch("to") ] }.freeze
    end

    CRITERION_STATES = { "criterion.started" => "started", "criterion.passed" => "passed",
                         "criterion.reopened" => "open" }.freeze

    # What an event does to its task's replay columns.
    def move(task, event, payload)
      case event.type
      when "task.contract_changed"
        task.merge!("contract_version" => payload.fetch("contract_version"),
          "minimum_strength_rank" => payload.fetch("minimum_strength_rank"))
      when "task.ready" then task["state"] = "ready"
      when "task.promoted" then task["state"] = "backlog"
      when "task.returned" then back(task, "backlog")
      when "task.claimed"
        task.merge!("state" => "working", "holder_seat_id" => payload.fetch("seat_id"), "builder_seat_id" => payload.fetch("seat_id"))
      when "task.submitted" then task.merge!("state" => "in_review", "holder_seat_id" => nil)
      when "task.released", "task.lease_expired"
        if task["state"] == "working"
          back(task, "ready")
        else
          task["holder_seat_id"] = nil
        end
      when "action.requested", "action.build_requested" then task["state"] = "finishing"
      when "task.reassigned" then task["minimum_strength_rank"] = payload.fetch("minimum_strength_rank")
      when "task.done" then task.merge!("state" => "done", "holder_seat_id" => nil)
      when "task.cancelled" then task.merge!("state" => "cancelled", "holder_seat_id" => nil, "builder_seat_id" => nil)
      when "review.failed"
        payload[LEASE_FIELD] ? task.merge!("state" => "working") : back(task, "ready")
        task["round"] += 1
      when "task.returned_for_rework"
        if (seat = payload[LEASE_FIELD])
          task.merge!("state" => "working", "builder_seat_id" => seat)
        else
          back(task, "ready")
        end
        task["round"] += 1
      end
      task["holder_seat_id"] = payload[LEASE_FIELD] if payload[LEASE_FIELD]
      if ENDS_PROVISIONAL.include?(event.type)
        task.delete("provisional")
        task.delete("provisional_failed")
        task.delete("claim_settled_at")
      end
    end

    # --- rules and rule checks -------------------------------------------------

    def rule(projection, event, payload)
      rules = projection[:rules]
      case event.type
      when "rule.created"
        rules[event.subject_id] = { "enabled" => payload.fetch("enabled"), "current_version" => payload.fetch("version") }
      when "rule.changed", "rule.reverted" then rules.fetch(event.subject_id)["current_version"] = payload.fetch("version")
      when "rule.enabled", "rule.disabled" then rules.fetch(event.subject_id)["enabled"] = event.type == "rule.enabled"
      end
    end

    def check(projection, event, payload, task)
      checks = projection[:rule_checks]
      row = (checks[event.subject_id] ||= { "result" => nil, "overridden_by_user_id" => nil, "overridden_at" => nil })
      case event.type
      when "check.queued"
        row["result"] = nil
        provisional(task, payload, event.subject_id)
      when "check.finished"
        row["result"] = payload.fetch("result")
        settle_claim_check(task, payload, event.subject_id, event.at)
      when "check.overridden" then row.merge!("overridden_by_user_id" => event.actor_id, "overridden_at" => event.at)
      end
    end

    # The check a rule's hold names (DB-49): the row held at the re-run
    # limit has no other event before it is let through or withdrawn
    # (RD-45), so its hold.opened makes it, with no result.
    def held_check(projection, check_id, reason)
      return unless check_id

      row = (projection[:rule_checks][check_id] ||= { "result" => nil, "overridden_by_user_id" => nil, "overridden_at" => nil })
      # A row held at the re-run limit has no result, also when the row was
      # met before and withdrawn (a release ended the command that held it;
      # meeting it again holds it again, milestone 4 review, finding 2).
      row["result"] = nil if reason == "rerun_limit"
    end

    # A provisional claim's claimant holds the Ready task (RE-5, DB-43),
    # while its blocking claim checks run. A warn rule's check never keeps
    # a claim waiting (Rules::Reentry step 3, RC-16), so it is not among
    # them: a claim with no blocking check is claimed in the same command.
    def provisional(task, payload, check_id)
      return unless task && payload["hook"] == CLAIM_HOOK && payload["claimant_seat_id"] && payload["blocking"]

      task["holder_seat_id"] = payload.fetch("claimant_seat_id")
      (task["provisional"] ||= Set.new) << check_id
    end

    # A claim check's result (DB-43). The engine decides a pending claim
    # only once none of its blocking checks is still running
    # (Rules::Reentry, steps 3 and 6), so the claimant holds the Ready task
    # until then: when the last running blocking check of the claim has
    # its result, a failure or an error among them ends the provisional
    # claim, and so does every one of them withdrawn (a rule turned off
    # leaves the claim waiting on the others, L379); otherwise task.claimed
    # follows. A warn rule's check settles nothing.
    def settle_claim_check(task, payload, check_id, at)
      return unless task && payload["hook"] == CLAIM_HOOK && task["provisional"]&.delete?(check_id)

      result = payload.fetch("result")
      task["provisional_failed"] = true if %w[failed error].include?(result)
      return unless task["provisional"].empty?

      if task.delete("provisional_failed") || result == "withdrawn"
        lapse(task)
      else
        task["claim_settled_at"] = at
      end
    end

    # The provisional claim lapses (DB-43): its check failed, erred or was
    # withdrawn, or a hold opened on the task.
    def lapse(task)
      task.delete("provisional_failed") if task
      return unless task && task["state"] == "ready" && task.delete("provisional")

      task["holder_seat_id"] = nil
    end

    # The task returns to Ready or Backlog: no holder and no builder.
    def back(task, state)
      task.merge!("state" => state, "holder_seat_id" => nil, "builder_seat_id" => nil)
    end

    def spend(projection, event, payload)
      project = event.project_id && projection[:projects][event.project_id]
      project["spent"] += BigDecimal(payload.fetch("spend").to_s) if project
    end

    # --- task_steps -----------------------------------------------------------

    def table_steps(workspace_id) = step_rows(workspace_id)

    # The step rows the tracker gives when the log is appended again, read
    # inside a savepoint that is rolled back.
    def rebuilt_steps(workspace_id)
      rebuilt = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        TaskStep.where(workspace_id: workspace_id).delete_all
        each_event(workspace_id) { |event| Steps.on_event(nil, event) if event.task_id }
        rebuilt = step_rows(workspace_id)
        raise ActiveRecord::Rollback
      end
      rebuilt
    end

    def step_rows(workspace_id)
      TaskStep.where(workspace_id: workspace_id).pluck(*STEP_COLUMNS)
        .map { |values| STEP_COLUMNS.zip(values).to_h }
        .sort_by { |row| [ row.fetch("task_id"), row.fetch("opened_at"), row.fetch("opening_event_id"), row.fetch("kind") ] }
    end

    # --- comparing ------------------------------------------------------------

    def compare(log, tables)
      log.keys.flat_map do |table|
        ids = (log.fetch(table).keys + tables.fetch(table).keys).uniq.sort_by(&:to_s)
        ids.flat_map { |id| compare_row(table, id, log.fetch(table)[id], tables.fetch(table)[id]) }
      end
    end

    def compare_row(table, id, from_log, from_table)
      return [ "#{table} #{id}: the table has a row the log does not make" ] if from_log.nil?
      return [ "#{table} #{id}: the log makes a row the table does not have" ] if from_table.nil?

      (from_log.keys | from_table.keys).excluding(*INTERNAL).filter_map do |column|
        next if from_log[column] == from_table[column]

        "#{table} #{id} #{column}: the log says #{from_log[column].inspect}, the table says #{from_table[column].inspect}"
      end
    end

    def compare_steps(rebuilt, table)
      return [] if rebuilt == table

      missing = rebuilt - table
      extra = table - rebuilt
      missing.map { |row| "task_steps: the log makes #{describe(row)}, which the table does not have" } +
        extra.map { |row| "task_steps: the table has #{describe(row)}, which the log does not make" }
    end

    def describe(row)
      "#{row.fetch("kind")} of task #{row.fetch("task_id")} opened by #{row.fetch("opening_event_id")} " \
        "(#{row.except("task_id", "kind", "opening_event_id").compact.map { |key, value| "#{key} #{value}" }.join(", ")})"
    end

    # --- reading ----------------------------------------------------------------

    def rows(scope, columns)
      scope.pluck(:id, *columns).to_h { |id, *values| [ id, columns.zip(values).to_h ] }
    end

    # Yields the workspace's events in seq order, a batch at a time.
    def each_event(workspace_id, &block)
      after = 0
      loop do
        batch = Event.where(workspace_id: workspace_id).where("seq > ?", after).order(:seq).limit(BATCH).to_a
        batch.each(&block)
        break if batch.size < BATCH

        after = batch.last.seq
      end
    end

    # Runs the block in one snapshot and rolls everything back.
    def snapshot
      result = nil
      options = ActiveRecord::Base.lease_connection.transaction_open? ? { requires_new: true } : { isolation: :repeatable_read }
      ActiveRecord::Base.transaction(**options) do
        result = yield
        raise ActiveRecord::Rollback
      end
      result
    end
  end
end
