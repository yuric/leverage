require "set"

module Leverage
  # The log audit (PRD L896: each command wrote the events the lifecycle
  # table names for it, plus only the side events the PRD requires; L895:
  # the steps partition each task's life; milestone 2 plan §2.1). It reads
  # a workspace's log and lists every disagreement as a line; an empty list
  # means the log passes.
  #
  # Commands. The workspace lock gives each command its own at. Keyed
  # events group by command_id and at, and keyless events form consecutive
  # runs at that time. A group with a key is the
  # command of the commands row with that key (by the caller its actor
  # names when several callers used one key; when the row is gone, purged
  # after 7 days, every command whose rows write the group's first event is
  # tried). A group with no key is app-written: task.lease_expired is
  # builder_lease_expiry, review.lease_expired review_lease_expiry, and a
  # hold.closed of a credential hold (credential_limit or
  # credential_signed_out) with neither is credential_hold_release
  # (milestone 3 plan §2.1 rule 8), one group per task. One command may
  # apply several timers of one task (Timers.apply_task_timers: the
  # credential hold when it is due first, then the lease), so a task's
  # events are cut before each lease end, and each run is matched to its
  # own timer. Any other event with no key is a finding.
  #
  # For each group, the task's state before it is folded from the log, and
  # the command's state_machine.json rows from that state are matched as
  # milestone 1's traces test matches a trace: a row fits when every event
  # it names was written; the events must all belong to the fitting rows
  # (their events, conditional events and side events) or be side events
  # the registry marks written_as_side_event; and the state the events lead
  # to must be a fitting row's. A row with no state (a seat command whose
  # conditional event releases a task) is not held to a state. A refused
  # command writes no event of its own: only rule check, hold and Needs you
  # events.
  #
  # credential.switched is marked written_as_side_event, but the PRD (L896)
  # allows it only beside the rows that name it (milestone 3 plan §2.3): a
  # report that hands over at once, a credential hold's close, a fresh
  # lease on another account. So it must belong to a fitting row. One
  # command writes it with no row of its own that names it: an
  # override_check that approves a stopped action applies approve_action's
  # lease rows (AP-15, its row's note). Its switch is taken only on a
  # Finishing task, written by the app for a seat (no review, no job) in
  # the override's round, as the first switch caused by the
  # action.approved that the check.overridden caused, and only when that
  # approval grants its fresh lease to that seat.
  #
  # A seat's add_task of a Backlog task also runs Complete contract under
  # the same key (UX-11). When the seat wrote task.created with state
  # backlog, a task.contract_changed follows and every event is on that
  # one task, the group may also be read in two parts: add_task up to
  # task.contract_changed, and complete_contract from it on, from Backlog.
  # Nothing else is read so: not the owner's add_task, and not a task
  # created in another state.
  #
  # Before UX-2, New prompt (issue_landing_prompt) released the seat's
  # work (GA-17), and its row now writes no event. A group with an
  # issue_landing_prompt receipt, or with no receipt and a task released
  # with the old reason new_prompt, is read as that old command instead
  # of being matched to a row, when it holds the owner's release of the
  # one task that seat built or of reviews that seat had started, and
  # beside them only the withdrawn checks and jobs of that seat's own
  # waiting commands, the holds and Needs you items the release or those
  # withdrawals close, the hold and item on a Finishing task that seat
  # built, and the "No reviewer is eligible" item
  # (historical_prompt_release?). The log does not say which build wrote
  # a group, so this reading has no end date (UX-17).
  #
  # A command whose rows have no state (report_request_result, change_seat:
  # a verified login may close the credential holds of several tasks) may
  # touch several tasks. Any other touches its own task (its first event's),
  # and beside it only the side events a row writes on another task: the
  # "Account signed out" item a sign-out opens on another task's
  # credential_limit hold (HE-11, OTHER_TASK), and the provider rule's
  # applied rows review claim-next writes on the tasks of the reviews it
  # skips (RC-50, RD-12; OTHER_TASK_OF). A project pause holds its other
  # tasks and withdraws their provisional claims before opening those holds.
  #
  # Milestone 4 (its plan RE-3, RT-4):
  #
  # A command that waits on a model check (a pending transition with its
  # key) writes, when it is sent, only rule check, job, hold and Needs you
  # events; its own row's events come later, under its key, in whichever
  # command or timer brings the last result (RE-3), and are matched then
  # as the waiting command's rows from the task's state. Events under a
  # key at another time than the command's own are allowed only when a
  # pending transition of that key exists. A job result whose Complete
  # contract waits (RE-6) is matched as the job result. A gate that fails
  # at a hook whose failed gate is hold_contract_incomplete reads as the
  # gated row with the contract change and the hold, and its from-state as
  # its to-state (rule 7, RD-10), as the traces' test reads it.
  #
  # Events with no key also come from the job timers (job.timed_out), from
  # the workspace timers orchestrator_offline and reviewer_eligibility
  # (their Needs you items name them, or an errored check's history names
  # recovery before the offline item opens) and from the one-time write
  # of the shipped rules (rule.created). reviewer_eligibility also closes
  # the workspace cap's item (agent_tasks_at_limit, UX-14) and never opens
  # it: a refused add_task does, under its key. Several timers on one task
  # can have the same effective time when their due times precede its
  # latest event.
  #
  # The gate (RT-4, test 4): no task.ready, task.claimed, task.submitted or
  # review.passed is written by a command that had, at its hook, an
  # enabled blocking gate in its frozen set (the pending transition's, or
  # the rules on at that point of the log; a frozen rule turned off or
  # removed before the move is not enabled) without a rule check row of
  # that version, hook, round and subject that passed, did not apply, was
  # withdrawn or was overridden. A seat's add_task that wrote task.ready
  # is held to the task.before_ready gate, as the Complete contract it ran.
  #
  # Steps. Each task's rows, in the order they opened: the first opens at
  # task.created's time, on task.created itself or, for a task a seat
  # created in Backlog, on a later event of the same command that opens
  # its kind (the creator's Complete contract changes the step in place);
  # each closes where the next opens (the same time, in the same
  # command), at most one is open, none after task.done or task.cancelled
  # (where the last closes), none is negative, and they sum to the task's
  # lifetime. A task's effective times never go backwards (L120).
  module LogAudit
    TIMER_EVENTS = { "task.lease_expired" => "builder_lease_expiry", "review.lease_expired" => "review_lease_expiry" }.freeze
    CREDENTIAL_HOLD_RELEASE = "credential_hold_release".freeze
    RESTART_EVENTS = %w[seat.run_restart_queued seat.run_restart_exhausted seat.run_restart_reset].freeze
    ROW_ONLY = %w[credential.switched].freeze
    OTHER_TASK = %w[inbox.opened].freeze
    # A command's events on other tasks than its own, by command: review
    # claim-next records the provider rule's applied row for each review it
    # skips, on that review's task (RC-50, RD-12).
    OTHER_TASK_OF = { "claim" => %w[check.finished], "claim_review" => %w[check.finished] }.freeze
    TERMINAL = %w[task.done task.cancelled].freeze
    REFUSED_MAY_WRITE = /\A(check|hold|inbox|job)\./
    # A verdict refused not_eligible by the lineage rule gives the review
    # back (FR-208; AgentManagement.after_refusal).
    REFUSED_VERDICT_MAY_WRITE = /\A(check|hold|inbox|job)\.|\Areview\.released\z/
    VERDICTS = %w[pass_review fail_review].freeze
    # What a command writes when it is sent and then waits (RE-3).
    WAITING_MAY_WRITE = REFUSED_MAY_WRITE
    JOB_TIMERS = %w[
      check_queue_timeout check_run_timeout contract_draft_job_queue_timeout contract_draft_job_run_timeout
      question_job_queue_timeout question_job_run_timeout
    ].freeze
    # The workspace timers and the one-time write, by what their events name.
    ITEM_TIMERS = { "orchestrator_offline" => "orchestrator_offline", "no_reviewer_eligible" => "reviewer_eligibility",
                    "refused_for_every_agent" => "reviewer_eligibility" }.freeze
    # The items a workspace timer only closes: a refused add_task opens the
    # workspace cap's item under its own key, and the sweep closes it once
    # the workspace is under the cap (UX-14).
    ITEM_CLOSERS = { "agent_tasks_at_limit" => "reviewer_eligibility" }.freeze
    INSTALL = "install_shipped_rules".freeze
    INSTALL_IMAGINARIUM = "install_imaginarium_project".freeze
    # The withdrawals a timer that ends a waiting command writes before its
    # lease end (rule 11).
    CANCEL_EVENTS = %w[check.finished job.withdrawn hold.closed inbox.resolved].freeze
    # The moves a gate guards (RT-4), the command that writes each, and its hook.
    GATED = { "complete_contract" => [ "task.ready", "task.before_ready" ], "claim" => [ "task.claimed", "task.before_claim" ],
              "submit" => [ "task.submitted", "task.before_submit" ], "pass_review" => [ "review.passed", "task.before_done" ] }.freeze
    CLEARED = %w[passed not_applicable withdrawn].freeze
    ACTION_HOOK = "action.requested".freeze
    ACTION_WORK = %w[action.started action.reported_done].freeze
    ACTION_COMPLETE = %w[done waived].freeze
    # A command that runs another entry as its requester inside it (RE-6:
    # a planner's draft result is Complete contract): its events are its
    # own row's and, on the task, the other entry's.
    RUN_AS = { "submit_job_result" => "complete_contract" }.freeze
    OWN_ONLY = %w[job. cost.reported].freeze
    ACTION_RESULTS = { "action.approved" => "approve_action", "action.stopped" => "stop_action" }.freeze
    LEASE_FIELD = "lease_seat_id".freeze

    Group = Data.define(:command_id, :at, :events)

    module_function

    # Every finding for the workspace, as lines. after_seq: audit only the
    # commands after it (the log before it is still folded for the tasks'
    # states), for a log whose start was built by a test's Scenario.
    def call(workspace_id, after_seq: 0)
      audit = { states: {}, rounds: Hash.new(0), rules: {}, seen: Set.new, reclaim_wait_items: {} }
      states = audit.fetch(:states)
      findings = []
      directing = Directing.new(workspace_id)
      groups(workspace_id).each do |group|
        findings.concat(directing.findings(group, after_seq))
        if group.events.first.seq > after_seq
          findings.concat(audit_group(workspace_id, group, states, audit))
        else
          group.events.each { |event| states[event.task_id] = observe(states[event.task_id], [ event ]) if event.task_id }
        end
        note(group, audit)
      end
      findings + action_findings(workspace_id, after_seq) + step_findings(workspace_id, after_seq) + time_findings(workspace_id, after_seq)
    end

    # --- commands --------------------------------------------------------------

    # Keyed events belong to one command at one time, even when a pending
    # command completes under its own key between two of them (RE-3).
    # Keyless events share no such identity: a command can run a due timer
    # and later request actions after a keyed pass_review. Keep those
    # keyless runs on their own side of the task's move to Finishing.
    def groups(workspace_id)
      ordered = []
      keyed = {}
      keyless = nil
      Replay.each_event(workspace_id) do |event|
        if event.command_id
          keyless = nil
          group = keyed[[ event.command_id, event.at ]] ||= append_group(ordered, event)
        else
          keyless = append_group(ordered, event) unless keyless&.at == event.at
          group = keyless
        end
        group.events << event
      end
      ordered
    end

    def append_group(groups, event)
      Group.new(command_id: event.command_id, at: event.at, events: []).tap { |group| groups << group }
    end

    def audit_group(workspace_id, group, states, audit)
      row = command_row(workspace_id, group) if group.command_id
      label = "command #{group.command_id} (seq #{group.events.first.seq})"
      comment_metadata = comment_findings(group.events, row, label)
      reclaim_metadata = reclaim_wait_findings(group.events, audit)
      grants, events = separate_lease_grants(group.events) unless row&.command == "grant_action_lease"
      if grants.present?
        group = Group.new(command_id: group.command_id, at: group.at, events: events)
      end

      findings = if group.events.empty?
        []
      elsif group.command_id.nil?
        timer_groups(group, states)
      else
        pending = waiting(workspace_id, group.command_id, row)
        command_findings(group, row, pending, states, audit, label)
      end
      Array(grants).each do |grant|
        findings.concat(named(label, [ "grant_action_lease" ], grant, states))
      end
      findings + comment_metadata + reclaim_metadata + binding_findings(group.events, row, label, audit) + restart_findings(group.events, row)
    end

    def binding_findings(events, row, label, audit)
      bindings = events.select { |event| event.type == "workspace.hosted_account_bound" }
      return [] if bindings.empty?

      event = bindings.first
      return [ "#{label}: workspace bound more than once" ] if audit[:bound] || bindings.many?

      valid_actor = event.actor_kind == "owner" && event.actor_id == event.payload["user_id"]
      valid_receipt = !row || (row.command == "sign_in" && row.caller_kind == "owner" && row.caller_id == event.actor_id)
      return [] if valid_actor && valid_receipt && event.task_id.nil? && event.subject_id.nil?

      [ "#{label}: workspace binding does not match the owner or sign-in receipt" ]
    end

    def reclaim_wait_findings(events, audit)
      checks = events.select { |event| reclaim_wait_check?(event) }
      openings = events.select { |event| event.type == "inbox.opened" && event.payload["kind"] == ReclaimWait::ITEM }
      unmatched = openings.dup
      findings = checks.filter_map do |check|
        matching = unmatched.select { |event| event.task_id == check.task_id && event.cause_id == check.payload["subject_id"] }
        unmatched -= matching
        ready = audit.fetch(:states)[check.task_id] == "ready"
        next if ready && matching.one? && reclaim_wait_linked?(check, matching.first, audit.fetch(:rules))

        "seq #{check.seq}: reclaim wait check does not match its expiry, rule version or Needs you item"
      end
      findings + unmatched.map { |event| "seq #{event.seq}: reclaim wait item has no matching check" } +
        reclaim_wait_close_findings(events, audit.fetch(:reclaim_wait_items))
    end

    def reclaim_wait_close_findings(events, open)
      return [] if open.empty?

      events.group_by(&:task_id).filter_map do |task_id, group|
        next unless (item_id = open[task_id])

        ending = group.find { |event| ReclaimWait::ENDS_WAIT.include?(event.type) }
        closed = group.find { |event| event.type == "inbox.resolved" && event.subject_id == item_id }
        next if !ending && !closed
        next if ending && closed && reclaim_wait_close_linked?(ending, closed)

        "seq #{(ending || closed).seq}: reclaim wait item does not close with the end of the Ready wait"
      end
    end

    def reclaim_wait_close_linked?(ending, closed)
      return false unless ending.seq < closed.seq && closed.actor_kind == ending.actor_kind && closed.actor_id == ending.actor_id

      if ending.type == "task.cancelled"
        closed.payload["choice"] == "cancel"
      else
        closed.cause_id == ending.id && closed.payload["choice"].nil?
      end
    end

    def reclaim_wait_check?(event)
      event.type == "check.finished" && event.payload["hook"] == ReclaimWait::HOOK
    end

    def reclaim_wait_linked?(check, opened, rules)
      return false unless [ check, opened ].all? { |event| event.actor_kind == "app" && event.actor_id.nil? && event.command_id.nil? }
      return false unless check.seq < opened.seq && check.effective_at == opened.effective_at

      payload = check.payload
      expiry = task_history_before(check).where(type: ReclaimWait::READY_MOMENTS).order(:seq).last
      return false unless expiry&.type == "task.lease_expired" && expiry.id == opened.cause_id
      return false if task_history_before(check).exists?(type: "inbox.opened", cause_id: expiry.id)

      rule = rules[payload["rule_id"]]
      return false unless rule&.fetch(:enabled) && rule.fetch(:version_id) == payload["rule_version_id"]

      version = RuleVersion.find_by(id: rule.fetch(:version_id), workspace_id: check.workspace_id, key: ReclaimWait::RULE)
      return false unless version && check.effective_at >= expiry.effective_at + version.parameters.fetch("minutes").minutes

      inputs = { "expiry_event_id" => expiry.id }
      payload.values_at("subject_kind", "result", "effect", "input_hash") ==
        [ "event", "applied", ReclaimWait::ITEM, Gating.input_hash(hook: ReclaimWait::HOOK, inputs: inputs) ]
    end

    def restart_findings(events, row)
      events.filter_map do |event|
        next unless RESTART_EVENTS.include?(event.type)

        unless event.subject_kind == "seat" && event.subject_id == event.payload["seat_id"] &&
            event.task_id.nil? && event.round.nil? && event.project_id.nil? && restart_linked?(events, event, row)
          "seq #{event.seq}: #{event.type} has unexpected seat, helper request, Needs you or completed work metadata"
        end
      end
    end

    def restart_linked?(events, event, row)
      case event.type
      when "seat.run_restart_queued"
        request_id = event.payload["helper_request_id"]
        event.actor_kind == "app" && event.actor_id.nil? && event.command_id.nil? &&
          events.count { |other| other.payload["helper_request_id"] == request_id } == 1 &&
          HelperRequest.exists?(id: request_id, workspace_id: event.workspace_id, seat_id: event.subject_id,
            kind: "start_seat", requested_at: event.at)
      when "seat.run_restart_exhausted"
        events.any? do |opened|
          opened.type == "inbox.opened" && opened.subject_id == event.payload["inbox_item_id"] &&
            opened.payload["kind"] == SeatRestarts::ITEM && opened.cause_id == event.id
        end
      when "seat.run_restart_reset"
        restart_reset_linked?(events, event, row)
      end
    end

    def restart_reset_linked?(events, event, row)
      return false unless event.command_id && event.actor_id
      if event.actor_kind == "owner"
        return event.cause_id.nil? && (!row || (row.command == "start_seat" && row.caller_id == event.actor_id))
      end
      return false unless event.actor_kind == "seat" && event.actor_id == event.subject_id

      work = events.find { |other| other.id == event.cause_id && other.seq < event.seq }
      return false unless work && work.actor_kind == "seat" && work.actor_id == event.subject_id
      return false if work.type == "review.failed" && work.payload["failed_rule_check_id"]

      row ? SeatRestarts::COMPLETED_WORK[row.command] == work.type : SeatRestarts::COMPLETED_WORK.value?(work.type)
    end

    def comment_findings(events, row, label)
      comments = events.select { |event| event.type == "comment.added" }
      return [] if comments.empty?

      event = comments.first
      author_matches = case event.actor_kind
      when "owner" then event.actor_id && event.payload.key?("author_seat_id") && event.payload["author_seat_id"].nil?
      when "seat" then event.actor_id && event.payload["author_seat_id"] == event.actor_id
      end
      receipt_matches = !row || (row.result&.fetch("comment_id", nil) == event.subject_id &&
        row.caller_kind == event.actor_kind && row.caller_id == event.actor_id)
      replies = events.select { |other| Directing.comment_pair?(event, other) }
      reply = replies.first
      if reply
        receipt_matches = !row || comment_reply_receipt?(row, event)
      end
      side_effects_match = events.first == event && replies.size <= 1 && comment_side_effects?(event, reply, events.drop(1))
      if side_effects_match && event.task_id && event.payload["task_id"] == event.task_id &&
          event.subject_kind == "comment" && event.subject_id && author_matches && receipt_matches
        return []
      end

      [ "#{label}: comment.added has unexpected event or receipt metadata" ]
    end

    def comment_reply_receipt?(row, comment)
      return false unless Directing::REPLY_COMMANDS.include?(row.command) &&
        row.caller_kind == comment.actor_kind && row.caller_id == comment.actor_id

      reply_id = row.result&.fetch("reply_id", nil)
      reply_id == comment.subject_id || (row.command == "reply_to_agent_mention" && reply_id.nil?)
    end

    def comment_side_effects?(comment, reply, following)
      children, effects = following.partition do |event|
        event.type == "mention.created" && event.payload["source_comment_id"] == comment.subject_id &&
          Directing.same_post?(comment, event) && (reply || comment.actor_kind == "owner")
      end
      unless reply
        revision, *rest = effects
        if revision&.type == "inbox.revised"
          return false unless comment_revision?(comment, revision)
          return true if rest.empty?
          return false unless rest.one?

          withdrawal = rest.first
          return withdrawal.type == "job.withdrawn" && withdrawal.actor_kind == "app" && withdrawal.actor_id.nil? &&
            withdrawal.task_id == comment.task_id && withdrawal.cause_id == revision.id && withdrawal.seq > revision.seq &&
            Job.exists?(workspace_id: comment.workspace_id, id: withdrawal.subject_id, task_id: comment.task_id, kind: SolutionJobs::KIND,
              target_id: revision.subject_id, item_revision: revision.payload.fetch("revision") - 1)
        end
        return effects.size <= 2 && effects.all? { |event| comment_check?(comment, event) }
      end

      effects.all? do |event|
        next true if event == reply
        if event.type == "inbox.opened" && event.payload["kind"] == "agent_mentioned_you"
          children.any? { |child| child.id == event.cause_id && child.payload["seat_id"].nil? && child.seq < event.seq }
        elsif event.type == "inbox.resolved"
          event.payload["choice"] == "reply" && event.cause_id == reply.id && event.seq > reply.seq
        else
          false
        end
      end
    end

    def comment_revision?(comment, revision)
      return false unless comment.actor_kind == "owner" && revision.actor_kind == "app" && revision.actor_id.nil? &&
        revision.task_id == comment.task_id && revision.cause_id == comment.id && revision.subject_id == revision.payload["inbox_item_id"]

      item = InboxItem.find_by(workspace_id: comment.workspace_id, id: revision.subject_id, about_kind: "task", about_id: comment.task_id)
      item && InboxSolutions.definition(item.kind).fetch("revision_bumped_by").include?("add_comment")
    end

    def comment_check?(comment, check)
      return false if comment.actor_kind != "seat" || check.type != "check.finished" || check.task_id != comment.task_id

      payload = check.payload
      case payload.values_at("hook", "effect", "subject_kind")
      when %w[comment.added claim_renewed event]
        check.cause_id == comment.id && payload["subject_id"] == comment.id
      when %w[lease.length lease_length_selected seat]
        check.actor_kind == "app" && payload["subject_id"] == comment.actor_id
      else false
      end
    end

    # Finishing may grant an approved action a lease after a command,
    # even on another task or when the command was refused.
    def separate_lease_grants(events)
      leases = events.select { |event| event.type == "action.lease_granted" }.to_h { |event| [ event.id, [ event ] ] }
      return [ [], events ] if leases.empty?

      own = events.reject do |event|
        next true if leases.key?(event.id)
        if event.type == "credential.switched" && leases.key?(event.cause_id)
          leases.fetch(event.cause_id) << event
        elsif event.type == "check.finished" && event.payload["hook"] == "lease.length"
          grant = leases.values.find { |(made)| made.task_id == event.task_id && made.seq == event.seq + 1 }
          grant&.unshift(event)
        end
      end
      [ leases.values, own ]
    end

    def refused_may_write(row)
      verdict = VERDICTS.include?(row.command) && row.refusal.is_a?(Hash) && row.refusal["code"] == "not_eligible"
      verdict ? REFUSED_VERDICT_MAY_WRITE : REFUSED_MAY_WRITE
    end

    def command_findings(group, row, pending, states, audit, label)
      first = audit.fetch(:seen).add?([ group.command_id, row&.id ])
      findings = gate_findings(group, row, pending, audit, label)
      return findings + completion(group, pending, states, label) if pending && !first
      return findings + later_without_pending(group, row, states, label) if !first && row&.outcome != "refused"

      ran_now = pending && row && row.command != pending.command
      if (row&.outcome == "refused" && !ran_now) || (pending && row && row.command == pending.command)
        allowed = row&.outcome == "refused" ? refused_may_write(row) : WAITING_MAY_WRITE
        own = group.events.map(&:type).grep_v(allowed)
        advance(group.events, states)
        verb = row&.outcome == "refused" ? "was refused" : "waited"
        return findings if own.empty?

        return findings + [ "#{label}: #{row&.command || pending.command} #{verb} but wrote #{own.uniq.join(", ")}" ]
      end
      if (row.nil? || row.command == "issue_landing_prompt") && historical_prompt_release?(group.events, states, receipt: row)
        advance(group.events, states)
        return findings
      end

      names = row ? [ row.command ] : candidates(group.events.first.type)
      findings + named(label, names, group.events, states)
    end

    def named(label, names, events, states)
      problems = names.map { |name| match(name, events, states) }
      # A seat's add_task of a Backlog task, read in its two parts (UX-11):
      # add_task, then the Complete contract it ran under the same key.
      created = events.first
      if names.include?("add_task") && created.type == "task.created" && created.actor_kind == "seat" && created.payload["state"] == "backlog"
        contract = events.index { |event| event.type == "task.contract_changed" }
        if contract && events.all? { |event| event.task_id == created.task_id }
          problems << match("add_task", events.take(contract), states) +
            match("complete_contract", events.drop(contract), states.merge(created.task_id => "backlog"))
        end
      end
      if names.include?("submit_job_result") && events.any? { |event| event.type == "job.finished" }
        action = events.find { |event| ACTION_RESULTS.key?(event.type) }
        if action
          theirs, mine = events.partition { |event| event == action || event.cause_id == action.id }
          theirs.concat(mine.select { |event| %w[hold.opened inbox.opened].include?(event.type) && event.task_id == action.task_id })
          problems << match("submit_job_result", mine, states) + match(ACTION_RESULTS.fetch(action.type), theirs, states)
        end
      end
      names.filter_map { |name| RUN_AS[name] && [ name, RUN_AS[name] ] }.each do |own, other|
        finished = events.find { |event| event.type == "job.finished" }
        mine, theirs = events.partition do |event|
          event.type.start_with?(*OWN_ONLY) ||
            (finished && event.cause_id == finished.id && %w[seat.run_restart_reset inbox.resolved].include?(event.type))
        end
        next if theirs.empty?

        problems << match(own, mine, states) + match(other, theirs, states)
      end
      advance(events, states)
      best = problems.min_by(&:size)
      best.empty? ? [] : [ "#{label}: #{names.join(" or ")} #{best.join("; ")}" ]
    end

    # The pending transition a command's key stored, if it ever waited.
    def waiting(workspace_id, key, row)
      return unless row

      PendingTransition.where(workspace_id: workspace_id, command_key: key).order(:created_at).first
    end

    # A waiting command's own events, written later under its key (RE-3):
    # its rows from the task's state, with the gate's events beside them.
    def completion(group, pending, states, label)
      named(label, [ pending.command ], group.events, states)
    end

    # Events under a key at another time than its command's own, with no
    # pending transition of that key (RE-3 allows none).
    def later_without_pending(group, row, states, label)
      advance(group.events, states)
      [ "#{label}: #{row&.command || "a command"} wrote #{group.events.map(&:type).uniq.join(", ")} under its key " \
        "at another time than its own, though it never waited (RE-3)" ]
    end

    def timer_groups(group, states)
      expiries, other = group.events.partition do |event|
        event.type == "mention.attempt_ended" && event.payload["ending"] == "timed_out"
      end
      findings = expiries.flat_map do |event|
        named("events with no command (seq #{event.seq})", [ "mention_attempt_expiry" ], [ event ], states)
      end
      return findings if other.empty?

      name = workspace_timer(other)
      return findings + named("events with no command (seq #{other.first.seq})", [ name ], other, states) if name

      findings + other.group_by(&:task_id).flat_map do |task_id, task_events|
        timer_runs(task_events).flat_map { |events| timer_run(task_id, events, states) }
      end
    end

    # The workspace timer or the one-time write a group of events with no
    # key belongs to, by what they name, or nil. A group with a lease end
    # is task timers': the "No reviewer is eligible" item beside a
    # review.lease_expired is that timer's side event (SM-42), and a
    # command applies no workspace timer.
    def workspace_timer(events)
      return "agent_restart" if events.any? { |event| event.type == "seat.run_restart_queued" }
      return INSTALL if events.any? { |event| event.type == "rule.created" || (event.type == "rule.reverted" && event.actor_kind == "app") }
      return INSTALL_IMAGINARIUM if events.any? { |event| event.type == "project.created" }
      return "install_default_views" if events.all? { |event| event.type == "view.saved" }
      return if events.any? { |event| TIMER_EVENTS.key?(event.type) }

      events.select { |event| event.type.start_with?("inbox.") }.filter_map do |event|
        next ITEM_TIMERS[(event.payload || {})["kind"]] if event.type == "inbox.opened"

        kind = InboxItem.find_by(id: event.subject_id)&.kind
        ITEM_TIMERS[kind] || ITEM_CLOSERS[kind]
      end.first
    end

    # A job timeout always starts its timer. When the task's last effective
    # time clamps two due times together, a credential hold close can start
    # the next timer in that same instant. A lease expiry can close a seat's
    # credential hold itself, so leave those closes with the lease.
    def timer_runs(events)
      runs = []
      events.each do |event|
        run = runs.last
        if !run || event.effective_at != run.last.effective_at || event.type == "job.timed_out" ||
            (run.first.type == "job.timed_out" && credential_close?(event)) ||
            (TIMER_EVENTS.key?(event.type) && !CANCEL_EVENTS.include?(run.last.type))
          runs << []
        end
        runs.last << event
      end
      runs
    end

    def timer_run(task_id, events, states)
      types = events.map(&:type)
      names = timer_names(events)
      label = "events with no command (seq #{events.first.seq}, #{types.uniq.join(", ")})"
      problems = names.empty? ? [ "no timer writes them" ] : names.map { |name| match(name, events, states) }.min_by(&:size)
      advance(events, states) if task_id
      problems.empty? ? [] : [ "#{label}: #{names.join(" or ").presence || "no command"} #{problems.join("; ")}" ]
    end

    def timer_names(events)
      types = events.map(&:type)
      lease = types.filter_map { |type| TIMER_EVENTS[type] }.first
      return [ lease ] if lease
      return JOB_TIMERS if types.include?("job.timed_out")
      return [ "grant_action_lease" ] if types.include?("action.lease_granted")
      return [ "orchestrator_offline" ] if events.any? { |event| recovered_claim_hold?(event) }
      return [ "orchestrator_offline" ] if recovered_check_attempts?(events)
      return [ "request_action" ] if events.any? { |event| action_request_event?(event) }
      return [ "reclaim_wait" ] if events.any? { |event| reclaim_wait_check?(event) }
      return [ HOSTED_TIMER ] if events.any? { |event| hosted_timeout?(event) }

      [ credential_release(events) ].compact
    end

    HOSTED_TIMER = "hosted_request_timeout".freeze
    # The items hosted_request_timeout opens, as the app with no key: a
    # hosted hold's, or Live app change failed for a silent Share or Remove
    # app (FR-173, FR-175, FR-180, FR-187).
    HOSTED_TIMER_ITEMS = (HostedApps::HOLD_REASONS + [ HostedApps::CHANGE_FAILED ]).freeze

    def hosted_timeout?(event)
      event.type == "inbox.opened" && event.actor_kind == "app" && HOSTED_TIMER_ITEMS.include?((event.payload || {})["kind"])
    end

    # The orchestrator may return before its offline item was opened. Its
    # only timer event can be the close of an errored claim's check_error
    # hold (RC-37). Use the check's history, since the next claim may have
    # changed its result by the time the log is audited.
    def recovered_claim_hold?(event)
      return false unless event.type == "hold.closed" && event.actor_kind == "app" && event.payload["reason"] == "check_error"

      earlier = task_history_before(event)
      opened = earlier.where(subject_kind: "hold", subject_id: event.subject_id, type: %w[hold.opened hold.closed]).order(:seq).last
      return false unless opened&.type == "hold.opened" && opened.payload["reason"] == "check_error"

      check_id = opened.payload["rule_check_id"]
      return false unless check_id

      check = last_check_event(earlier, check_id)
      check&.type == "check.finished" && check.payload.values_at("hook", "result") == %w[task.before_claim error]
    end

    # A sweep can retry errored checks before it has opened an offline
    # item. Each retry queues a job of its own for a check still in error
    # under a check_error hold (PRD, When a check cannot run; GA-6).
    def recovered_check_attempts?(events)
      events.each_slice(2).all? do |check, job|
        next false unless check.type == "check.queued" && check.subject_kind == "rule_check" && check.actor_kind == "app"
        next false unless job&.type == "job.queued" && job.subject_kind == "job" && job.actor_kind == "app" &&
          job.payload["kind"] == "rule_check" && job.subject_id == check.payload["job_id"]

        earlier = task_history_before(check)
        finished = last_check_event(earlier, check.subject_id)
        hook = check.payload["hook"]
        next false unless hook != "task.before_claim" && finished&.type == "check.finished" &&
          finished.payload.values_at("hook", "result") == [ hook, "error" ]

        open_check_error?(earlier, check.subject_id)
      end
    end

    def open_check_error?(earlier, check_id) = !open_check_hold(earlier, check_id, "check_error").nil?

    # The hold.opened of the hold of this reason that names the check and
    # is still open at the end of earlier, or nil.
    def open_check_hold(earlier, check_id, reason)
      holds = earlier.where(subject_kind: "hold")
      opened = holds.where(type: "hold.opened").where("payload->>'reason' = ? AND payload->>'rule_check_id' = ?", reason, check_id)
        .order(:seq).last
      opened unless opened.nil? || holds.where(type: "hold.closed", subject_id: opened.subject_id).where("seq > ?", opened.seq).exists?
    end

    def task_history_before(event)
      Event.where(workspace_id: event.workspace_id, task_id: event.task_id).where("seq < ?", event.seq)
    end

    def last_check_event(earlier, check_id)
      earlier.where(subject_kind: "rule_check", subject_id: check_id, type: %w[check.queued check.finished check.overridden])
        .order(:seq).last
    end

    def action_request_event?(event)
      case event.type
      when "check.queued", "check.finished" then event.payload["hook"] == ACTION_HOOK
      when "hold.opened" then event.payload["reason"] == "owner_approval"
      else false
      end
    end

    # credential_hold_release when the events close a credential hold.
    def credential_release(events)
      closes = events.select { |event| event.type == "hold.closed" }
      return unless closes.any? && closes.all? { |event| credential_close?(event) }

      switches = events.select { |event| event.type == "credential.switched" }
      return unless switches.all? { |event| closes.any? { |close| close.id == event.cause_id && close.seq < event.seq } }

      CREDENTIAL_HOLD_RELEASE
    end

    def credential_close?(event)
      event.type == "hold.closed" && Holds::CREDENTIAL.include?(event.payload["reason"])
    end

    # The commands row a group of events belongs to.
    def command_row(workspace_id, group)
      rows = Command.where(workspace_id: workspace_id, key: group.command_id).to_a
      return rows.first if rows.size <= 1

      actors = group.events.map { |event| [ event.actor_kind, event.actor_id ] }
      rows.find do |row|
        actors.any? do |kind, id|
          id == row.caller_id && (kind == row.caller_kind || (kind == "app" && row.caller_kind == "helper"))
        end
      end || rows.first
    end

    # Every command whose rows write this event.
    def candidates(type)
      all_rows.select { |row| row.fetch("events").include?(type) || extra_events(row).include?(type) }
        .map { |row| row.fetch("command") }.uniq
    end

    # What is wrong with these events as one command of this name, from the
    # state their task was in; empty when a row fits.
    def match(name, events, states)
      tasks = events.filter_map(&:task_id).uniq
      named = rows_of(name)
      stateless = named.any? && named.none? { |row| row.fetch("from") || row.fetch("to") }
      others = []
      if tasks.size > 1 && !stateless
        allowed = OTHER_TASK + OTHER_TASK_OF.fetch(name, [])
        # The command's own task is that of its first event that is not one
        # it may write on another task.
        own = (events.find { |event| event.task_id && !allowed.include?(event.type) } || events.first).task_id
        others = events.select { |event| event.task_id && event.task_id != own }
        unless others.all? { |event| allowed.include?(event.type) || cross_task_side_event?(event, events, states) }
          return [ "touches #{tasks.size} tasks" ]
        end

        events -= others
        tasks = [ own ]
      end

      task = tasks.first unless tasks.size > 1
      state = task && states[task]
      types = events.map(&:type)
      # Reorder can write for several credentials. Remove has one target.
      if types.count("credential.removed") > 1
        return [ "wrote credential.removed more than once" ]
      end

      fresh = events.any? { |event| (event.payload || {})[LEASE_FIELD] }
      observed = task ? observe(state, events) : nil
      rows = named.select { |row| row.fetch("from").nil? || row.fetch("from") == state }
      kept = pick(rows, types, fresh, observed)
      return [ "has no row from #{state.inspect} that writes #{types.join(", ")}" ] if kept.empty?

      allowed = kept.flat_map { |row| row.fetch("events") + extra_events(row) }.to_set
      stray = (events + others).reject do |event|
        allowed.include?(event.type) || side_types.include?(event.type) ||
          action_override?(name, event, events, states[event.task_id])
      end
      problems = []
      resolutions = events.select { |event| Directing.automatic_resolution_event?(event) }
      unless resolutions.all? { |event| Directing.automatic_resolution?(event, events, states) }
        problems << "resolved a Blocked tag without the named task's Done event"
      end
      problems << "wrote #{stray.map(&:type).uniq.join(", ")}, which no matched row allows" unless stray.empty?
      stateful = kept.select { |row| row.fetch("from") || row.fetch("to") }
      if task && stateful.any? && stateful.none? { |row| (row.fetch("to") || row.fetch("from")) == observed }
        problems << "led #{task} from #{state.inspect} to #{observed.inspect}, which no matched row allows"
      end
      problems
    end

    # Before UX-2, New prompt released the seat's work (GA-17): the one
    # Working task it held, the reviews it held and the commands it had
    # waiting on them, and it opened a hold on a Finishing task it held.
    # Only the releases, cancelled checks, holds and inbox changes carried
    # its key.
    # A held job's immediate timeout wrote under its own keyless timer.
    # Side events alone go through the ordinary audit.
    #
    # The reading covers that seat's own work and nothing else: the
    # releases are the owner's, of a task the seat built and of reviews it
    # had started, a withdrawn check belongs to a command of that seat,
    # and a held Finishing task is one it built. The seat is the
    # receipt's; after key retention only a task release with the old
    # reason can identify the command, and that task's builder is the seat.
    #
    # Neither the receipt nor the events say which build wrote them, so
    # the reading has no end date: the audit cannot tell an old New prompt
    # from an issue_landing_prompt that released a landed seat's work now.
    # That the command releases nothing now is held by its own tests (UX-17).
    def historical_prompt_release?(events, states, receipt:)
      releases = events.select { |event| %w[task.released review.released].include?(event.type) }
      seat_id = prompt_seat(releases, receipt)
      return false unless seat_id

      events.all? do |event|
        state = states[event.task_id]
        case event.type
        when "task.released"
          state == "working" && event.actor_kind == "owner" && event.payload["reason"] == "new_prompt" &&
            Leases.builder_before(event) == seat_id
        when "review.released" then state == "in_review" && event.actor_kind == "owner" && reviewer_before(event) == seat_id
        when "check.finished" then prompt_withdrawal?(event, state, releases, seat_id)
        when "job.withdrawn"
          events.any? do |check|
            check.type == "check.finished" && check.task_id == event.task_id && check.seq < event.seq &&
              Steps.queued_for(check)&.payload&.fetch("job_id", nil) == event.subject_id
          end
        when "hold.opened"
          state == "finishing" && event.payload["reason"] == "action_unconfirmed" && Leases.builder_before(event) == seat_id
        when "hold.closed"
          reason = event.payload["reason"]
          cause = "task.released" if Holds::SEAT_BOUND.include?(reason)
          cause = "check.finished" if %w[check_error rerun_limit].include?(reason)
          events.any? { |other| other.type == cause && other.task_id == event.task_id && other.seq < event.seq }
        when "inbox.opened" then %w[unconfirmed_action no_reviewer_eligible].include?(event.payload["kind"])
        when "inbox.resolved"
          opened = task_history_before(event).find_by(type: "inbox.opened", subject_id: event.subject_id)
          kind = opened&.payload&.fetch("kind", nil)
          kind == "no_reviewer_eligible" || (%w[check_could_not_run check_past_rerun_limit limit_with_no_reset_time account_signed_out
                                                   token_stopped].include?(kind) &&
            events.any? { |other| other.type == "hold.closed" && other.task_id == event.task_id && other.seq < event.seq })
        else false
        end
      end
    end

    # The seat an old New prompt's releases are about, or nil when the
    # group is not one: no release, or more than one task released (a seat
    # holds one task). With the receipt, the seat it names; without it,
    # the builder of the task released with the old reason.
    def prompt_seat(releases, receipt)
      tasks = releases.select { |event| event.type == "task.released" }
      return nil if releases.empty? || tasks.size > 1
      return receipt.result&.fetch("seat_id", nil) if receipt

      Leases.builder_before(tasks.first) if tasks.first&.payload&.fetch("reason", nil) == "new_prompt"
    end

    # The seat that holds the review an event is about, read from the log:
    # the one that started it, when nothing has ended that since.
    def reviewer_before(event)
      last = task_history_before(event).where(subject_kind: "review", subject_id: event.subject_id,
        type: %w[review.started review.released review.lease_expired review.passed review.failed]).order(:seq).last
      last.actor_id if last&.type == "review.started"
    end

    def prompt_withdrawal?(event, state, releases, seat_id)
      return false unless event.subject_kind == "rule_check" && event.payload["result"] == "withdrawn"

      pending = withdrawn_pending(event, seat_id)
      return false unless pending
      return true if state == "ready" && pending.command == "claim" && claim_withdrawal?(event) &&
        event.payload.values_at("subject_kind", "subject_id") == [ "seat", pending.requester_id ]

      releases.any? do |release|
        release.task_id == event.task_id && release.seq > event.seq &&
          ((release.type == "task.released" && pending.command == "submit" && event.payload["hook"] == "task.before_submit") ||
           (release.type == "review.released" && pending.command == "pass_review" && event.payload["hook"] == "task.before_done"))
      end
    end

    # The seat's cancelled pending transition a withdrawn check belonged
    # to: the one its check.queued names. A check held at the re-run limit
    # was never queued (RD-45): its rerun_limit hold, still open when the
    # check is withdrawn, was opened by the waiting command under its own
    # key (Gate), so that key finds the transition. The check's row is not
    # read: meeting the same inputs again points it at the later command.
    def withdrawn_pending(event, seat_id)
      cancelled = PendingTransition.where(workspace_id: event.workspace_id, task_id: event.task_id, state: "cancelled",
        requester_kind: "seat", requester_id: seat_id)
      queued = Steps.queued_for(event)
      return cancelled.find_by(id: queued.payload["pending_transition_id"]) if queued

      held = open_check_hold(task_history_before(event), event.subject_id, "rerun_limit")
      cancelled.find_by(command_key: held.command_id) if held&.command_id
    end

    # An override can approve a stopped action or reenter an errored
    # action check. If reentry finds another failed gate, the stopped
    # event names that gate's finished check as its cause.
    def action_override?(name, event, events, state)
      return false unless name == "override_check"

      override = events.find { |candidate| candidate.type == "check.overridden" && candidate.task_id == event.task_id }
      return false unless override && override.seq < event.seq
      return event.cause_id == override.id if event.type == "action.approved"
      return state == "finishing" && override_lease_switch?(event, override, events) if event.type == "credential.switched"
      return false unless event.type == "action.stopped" && event.actor_kind == "app"

      cause = Event.find_by(id: event.cause_id, workspace_id: event.workspace_id, task_id: event.task_id,
        round: event.round, type: "check.finished")
      cause && cause.seq < event.seq && cause.subject_id != override.subject_id &&
        cause.payload.values_at("hook", "result", "subject_kind", "subject_id") ==
          [ ACTION_HOOK, "failed", "action", event.subject_id ]
    end

    # A stopped action approved by an override uses the approval's fresh
    # lease rules, including a switch to the credential the builder can use.
    def override_lease_switch?(event, override, events)
      return false unless event.actor_kind == "app" && event.actor_id.nil? && event.round == override.round

      seat_id, review_id, job_id = event.payload.values_at("seat_id", "review_id", "job_id")
      return false unless seat_id && review_id.nil? && job_id.nil?
      already_switched = events.any? do |earlier|
        earlier.type == "credential.switched" && earlier.cause_id == event.cause_id && earlier.seq < event.seq
      end
      return false if already_switched

      events.any? do |approval|
        approval.type == "action.approved" && approval.task_id == event.task_id && approval.round == event.round &&
          approval.id == event.cause_id && approval.cause_id == override.id &&
          override.seq < approval.seq && approval.seq < event.seq && approval.payload[LEASE_FIELD] == seat_id
      end
    end

    def cross_task_side_event?(event, events, states)
      if event.type == "job.queued" && event.subject_kind == "job" && event.payload["kind"] == SolutionJobs::KIND
        opener = events.find { |other| other.id == event.cause_id }
        return false unless opener&.type == "inbox.opened" && opener.subject_kind == "inbox_item" &&
          event.actor_kind == "app" && event.actor_id.nil? && opener.seq < event.seq &&
          opener.values_at(:task_id, :workspace_id, :project_id, :round, :command_id, :at, :effective_at) ==
            event.values_at(:task_id, :workspace_id, :project_id, :round, :command_id, :at, :effective_at)

        return Job.exists?(workspace_id: event.workspace_id, task_id: event.task_id, id: event.subject_id,
          kind: SolutionJobs::KIND, target_kind: "inbox_item", target_id: opener.subject_id, item_revision: 1) &&
          InboxItem.exists?(workspace_id: event.workspace_id, about_kind: "task", about_id: event.task_id,
            id: opener.subject_id, kind: opener.payload["kind"])
      end
      return wait_cancelled_revision?(event, events) if event.type == "inbox.revised"
      return wait_cancelled_withdrawal?(event, events) if event.type == "job.withdrawn" && wait_cancelled_job?(event)
      return Directing.automatic_resolution?(event, events, states) if Directing.automatic_resolution_event?(event)
      return project_pause_hold?(event, events) if event.type == "hold.opened"

      withdrawal = event
      if event.type == "job.withdrawn"
        return false unless event.subject_kind == "job" && event.subject_id

        withdrawal = events.find do |check|
          claim_withdrawal?(check) && check.task_id == event.task_id && check.project_id == event.project_id &&
            check.seq < event.seq && Steps.queued_for(check)&.payload&.fetch("job_id", nil) == event.subject_id
        end
      end
      return false unless claim_withdrawal?(withdrawal)

      events.any? do |hold|
        hold.task_id == event.task_id && hold.project_id == event.project_id && event.seq < hold.seq &&
          project_pause_hold?(hold, events, before: withdrawal.seq)
      end
    end

    # A cancel revises the waiting task's wait_cancelled item (ADR 0047). Only
    # that item, and only when this group's task.cancelled caused the revision.
    def wait_cancelled_revision?(event, events)
      return false unless event.subject_kind == "inbox_item" && event.subject_id

      cause = events.find { |other| other.id == event.cause_id }
      cause&.type == "task.cancelled" && cause.command_id == event.command_id && cause.seq < event.seq &&
        InboxItem.exists?(workspace_id: event.workspace_id, id: event.subject_id, about_kind: "task",
          about_id: event.task_id, kind: WaitCancelled::ITEM)
    end

    def wait_cancelled_job?(event)
      event.subject_kind == "job" && event.subject_id &&
        Job.exists?(workspace_id: event.workspace_id, id: event.subject_id, kind: SolutionJobs::KIND,
          target_kind: "inbox_item", task_id: event.task_id)
    end

    # The withdrawal of that item's solution job, caused by the revision.
    def wait_cancelled_withdrawal?(event, events)
      revision = events.find { |other| other.id == event.cause_id }
      return false unless revision&.type == "inbox.revised" && revision.seq < event.seq &&
        wait_cancelled_revision?(revision, events)

      Job.exists?(workspace_id: event.workspace_id, id: event.subject_id, target_id: revision.subject_id)
    end

    def claim_withdrawal?(event)
      event&.type == "check.finished" && event.subject_kind == "rule_check" &&
        event.payload.values_at("hook", "result") == %w[task.before_claim withdrawn]
    end

    def project_pause_hold?(hold, events, before: hold.seq)
      hold.type == "hold.opened" && hold.payload["reason"] == "project_paused" && events.any? do |pause|
        pause.type == "project.paused" && pause.project_id == hold.project_id && pause.id == hold.cause_id && pause.seq < before
      end
    end

    # The rows whose events were all written; on a tie, the rows the fresh
    # lease and the state reached pick, then the rows that name the most.
    def pick(rows, types, fresh, observed)
      fit = rows.select { |row| (row.fetch("events") - types).empty? }
      return [] if fit.empty?

      if fit.any? { |row| row.fetch("builder_lease") == "fresh" } && fit.any? { |row| row.fetch("builder_lease") != "fresh" }
        fit = fit.select { |row| (row.fetch("builder_lease") == "fresh") == fresh }
      end
      if fit.any? { |row| row.fetch("from") || row.fetch("to") }
        leads = fit.select { |row| (row.fetch("to") || row.fetch("from")) == observed }
        fit = leads unless leads.empty?
      end
      most = fit.map { |row| row.fetch("events").size }.max
      fit.select { |row| row.fetch("events").size == most }
    end

    def advance(events, states)
      events.group_by(&:task_id).each { |task, group| states[task] = observe(states[task], group) if task }
    end

    # The state a task's events lead to, read from the events alone.
    def observe(state, events)
      events.reduce(state) do |current, event|
        payload = event.payload || {}
        case event.type
        when "task.created" then StoredEvents.task_state(payload["state"])
        when "task.promoted", "task.returned" then "backlog"
        when "task.ready", "task.reassigned" then "ready"
        when "task.claimed" then "working"
        when "task.submitted" then "in_review"
        when "task.done" then "done"
        when "task.cancelled" then "cancelled"
        when "action.requested", "action.build_requested" then current == "in_review" ? "finishing" : current
        when "review.failed", "task.returned_for_rework" then payload[LEASE_FIELD] ? "working" : "ready"
        when "task.released", "task.lease_expired" then current == "working" ? "ready" : current
        else current
        end
      end
    end

    def all_rows
      @all_rows ||= Contract.state_machine.fetch("groups").flat_map { |group| group.fetch("rows") }
    end

    # A command's rows that complete, with the row a failed
    # hold_contract_incomplete gate reads as (rule 7, RD-10): the gated
    # row's contract change and the hold, staying in its state; and, where
    # the failed gate is failed_review, fail_review's rows (SM-6: a failed
    # review in full). An install can instead write only superseded-default
    # reverts (UI-5), and a sign-up logged before DB-53 no project.created
    # (DB-54).
    def rows_of(name)
      @rows_of ||= {}
      @rows_of[name] ||= begin
        rows = all_rows.select { |row| row.fetch("command") == name && row.fetch("refusal").nil? }
        failed_review = rows.any? { |row| failed_gates[row.fetch("hook")] == "failed_review" } ? rows_of("fail_review") : []
        failed_action = name == "request_action" ? rows_of("stop_action") : []
        rows + rows.filter_map { |row| alternative_row(row) } + failed_review + failed_action
      end
    end

    def alternative_row(row)
      if row.fetch("command") == INSTALL
        reverted = row.fetch("conditional_events").find { |entry| entry.fetch("when") == "rule_on_superseded_default" }
        return row.merge("events" => [ reverted.fetch("event") ]) if reverted
      end
      # A sign-up logged before DB-53 wrote no project.created (DB-54).
      if row.fetch("command") == "create_owner" && row.fetch("events").include?("project.created")
        return row.merge("events" => row.fetch("events") - [ "project.created" ])
      end
      failed_gate_row(row)
    end

    def failed_gate_row(row)
      return unless failed_gates[row.fetch("hook")] == "hold_contract_incomplete"

      row.merge("events" => (row.fetch("events") & [ "task.contract_changed" ]) + [ "hold.opened" ], "to" => row.fetch("from"))
    end

    def failed_gates
      @failed_gates ||= Contract.hooks.fetch("hooks").to_h { |entry| [ entry.fetch("hook"), entry["failed_gate"] ] }
    end

    # --- the gate (RT-4) ---------------------------------------------------------

    # What a group tells the audit for later groups: rule switches and
    # versions, and each task's round.
    def note(group, audit)
      group.events.each do |event|
        audit[:bound] = true if event.type == "workspace.hosted_account_bound"
        note_rule(event, audit.fetch(:rules))
        open = audit.fetch(:reclaim_wait_items)
        if event.type == "inbox.opened" && event.payload["kind"] == ReclaimWait::ITEM
          open[event.task_id] = event.subject_id
        elsif event.type == "inbox.resolved" && open[event.task_id] == event.subject_id
          open.delete(event.task_id)
        end
        audit.fetch(:rounds)[event.task_id] += 1 if %w[review.failed task.returned_for_rework].include?(event.type)
      end
    end

    def note_rule(event, rules)
      payload = event.payload || {}
      case event.type
      when "rule.created" then rules[event.subject_id] = { enabled: payload["enabled"], version_id: payload["rule_version_id"] }
      when "rule.changed", "rule.reverted" then rules.fetch(event.subject_id)[:version_id] = payload["rule_version_id"]
      when "rule.enabled", "rule.disabled" then rules.fetch(event.subject_id)[:enabled] = event.type == "rule.enabled"
      when "rule.removed" then rules.fetch(event.subject_id)[:enabled] = false
      end
    end

    # --- outward actions (AT-4) -------------------------------------------------

    # A command can complete a pending command under a different key between
    # two of its own events. The action audit follows seq, so neither that
    # grouping nor a later check result can clear an earlier approval.
    def action_findings(workspace_id, after_seq)
      events = Event.where(workspace_id: workspace_id)
      return [] unless events.where(type: [ ACTION_HOOK, "action.approved", "task.done", *ACTION_WORK ]).exists?

      ActionAudit.new(workspace_id, after_seq).call
    end

    class ActionAudit
      def initialize(workspace_id, after_seq)
        @workspace_id = workspace_id
        @after_seq = after_seq
        @rules = {}
        @gate_versions = RuleVersion.where(workspace_id: workspace_id, hook: ACTION_HOOK)
          .select { |version| LogAudit.blocking_gate?(version, ACTION_HOOK) }.index_by(&:id)
        @check_ids = RuleCheck.where(workspace_id: workspace_id, hook: ACTION_HOOK).pluck(:id).to_set
        @reviews = Set.new
        @requests = {}
        @approvals = Set.new
        @approved_starts = {}
        @confirmed_reports = Set.new
        @actions = Hash.new { |tasks, task_id| tasks[task_id] = {} }
        @checks = {}
        @action_checks = Hash.new { |gates, key| gates[key] = [] }
        @findings = []
      end

      def call
        Replay.each_event(@workspace_id) do |event|
          LogAudit.note_rule(event, @rules)
          observe(event) if event.task_id
        end
        @findings
      end

      private

      def observe(event)
        round = [ event.task_id, event.round ]
        action = [ *round, event.subject_id ]
        case event.type
        when "review.passed"
          @reviews << round
        when ACTION_HOOK
          @requests[action] = @rules.values.filter_map { |rule| @gate_versions[rule[:version_id]] if rule[:enabled] }
        when "check.queued", "check.finished"
          note_check(event, round)
        when "check.overridden"
          @checks[event.subject_id][:overridden] = true if @checks.key?(event.subject_id)
        when "action.approved"
          approve(event, round, action)
        when "inbox.resolved"
          note_carried_action(event, round) if event.actor_kind == "owner" && event.payload["choice"] == "offer_again"
        when *ACTION_WORK
          approved = @approvals.include?(action)
          @approved_starts[event.subject_id] = event.round if approved && event.type == "action.started"
          confirmed_report = event.type == "action.reported_done" && @confirmed_reports.include?(action)
          finding(event, "has no earlier action.approved for the action in the same round") unless approved || confirmed_report
        when "task.done"
          open = @actions[event.task_id].reject { |_, row| ACTION_COMPLETE.include?(row.fetch("state")) }
          finding(event, "has unresolved action IDs #{open.keys.join(", ")}") if open.any?
        end
        Replay.project_actions(@actions[event.task_id], event)
      end

      def note_check(event, round)
        payload = event.payload
        return unless payload["hook"] == ACTION_HOOK && payload["subject_kind"] == "action" && @check_ids.include?(event.subject_id)

        key = [ *round, payload["subject_id"], payload["rule_version_id"] ]
        row = @checks[event.subject_id] ||= { overridden: false }
        @action_checks[key] << event.subject_id unless @action_checks[key].include?(event.subject_id)
        row[:result] = payload["result"]
      end

      def approve(event, round, action)
        finding(event, "has no earlier review.passed for the same round") unless @reviews.include?(round)
        frozen = @requests[action]
        finding(event, "has no earlier action.requested for the action in the same round") unless frozen
        Array(frozen).each do |version|
          next if cleared?(action, version)

          finding(event, "passed the blocking gate of rule #{version.rule_id} (version #{version.version}) " \
            "with no earlier check that passed, did not apply, was withdrawn or was overridden")
        end
        @approvals << action
      end

      # An owner can authorize a replacement builder to finish an action
      # started under approval in a previous round (FR-180). The item
      # names one action; it authorizes a report and never a new Start.
      def note_carried_action(event, round)
        item = InboxItem.find_by(id: event.subject_id, workspace_id: @workspace_id, kind: "unconfirmed_action")
        return unless item

        action_id = Hold.where(id: item.hold_id, workspace_id: @workspace_id, task_id: event.task_id,
          reason: "action_unconfirmed").pick(:action_id)
        started = @approved_starts[action_id]
        return unless started && started < event.round && @actions[event.task_id].dig(action_id, "state") == "started"

        @confirmed_reports << [ *round, action_id ]
      end

      def cleared?(action, version)
        @action_checks[[ *action, version.id ]].any? do |id|
          row = @checks.fetch(id)
          row[:overridden] || CLEARED.include?(row[:result])
        end
      end

      def finding(event, problem)
        @findings << "seq #{event.seq}: #{event.type} #{problem}" if event.seq > @after_seq
      end
    end

    def gate_findings(group, row, pending, audit, label)
      command = pending&.command || row&.command
      other = RUN_AS[command]
      # A seat's add_task runs Complete contract, at its hook (UX-11).
      other = "complete_contract" if command == "add_task" && row&.caller_kind == "seat"
      command = other if other && group.events.any? { |event| event.type == GATED.fetch(other).first }
      move, hook = GATED[command]
      if command == "claim_review"
        move, hook = "review.started", "review.assign"
      end
      return [] unless move

      group.events.select { |event| event.type == move }.flat_map do |event|
        versions = frozen(pending, audit).select { |version| blocking_gate?(version, hook) }
        rules = audit.fetch(:rules)
        if (exclusion = give_back_finding(event, rules))
          next [ "#{label}: #{move} #{exclusion}" ]
        end
        versions.reject { |version| cleared?(event, version, hook, audit.fetch(:rounds)[event.task_id]) }.map do |version|
          "#{label}: #{move} past the blocking gate of rule #{version.rule_id} (version #{version.version}) " \
            "with no check that passed, did not apply, was withdrawn or was overridden"
        end
      end
    end

    # The rule versions the command was asked with whose rules are on at
    # this point of the log: its pending transition's (a frozen rule
    # turned off or removed since no longer blocks, L380, L976, even when
    # its check had already failed), or the rules on now. A frozen rule
    # the log never created (a test's setup) counts as on.
    def frozen(pending, audit)
      rules = audit.fetch(:rules)
      return RuleVersion.where(id: rules.values.select { |rule| rule[:enabled] }.pluck(:version_id)).to_a unless pending

      RuleVersion.where(id: pending.frozen_rule_version_ids).to_a.reject { |version| rules[version.rule_id]&.fetch(:enabled) == false }
    end

    def blocking_gate?(version, hook)
      version.key != Rules::Checkers::GiveBackExclusion::KEY &&
        version.hook == hook && version.kind == "gate" && version.on_fail != "warn" && Rules::AppCheckers.runs?(version)
    end

    def give_back_finding(event, rules)
      return unless %w[task.claimed review.started].include?(event.type)

      enabled = rules.values.select { |rule| rule[:enabled] }.pluck(:version_id)
      version = RuleVersion.find_by(id: enabled, key: Rules::Checkers::GiveBackExclusion::KEY, on_fail: "block")
      return unless version

      task = Task.find(event.task_id)
      review_id = event.subject_id if event.type == "review.started"
      actor_id = review_id ? event.actor_id : event.payload.fetch("seat_id")
      releases = Rules::Checkers::GiveBackExclusion.releases(task, review_id: review_id, before: event.seq)
      return unless releases.key?(actor_id) && give_back_scope_at?(version, task, event)

      "was claimed again after a give-back with no intervening owner action"
    end

    def give_back_scope_at?(version, task, event)
      return Rules::Scope.covers?(version, task, project_id: event.project_id) unless version.scope_kind == "action_kinds"

      actions = {}
      Event.where(workspace_id: task.workspace_id, task_id: task.id).where("seq < ?", event.seq).order(:seq).each do |earlier|
        Replay.project_actions(actions, earlier)
      end
      active_ids = actions.reject { |_, row| Rules::Scope::GONE.include?(row.fetch("state")) }.keys
      Action.exists?(task_id: task.id, id: active_ids, kind: version.scope_values)
    end

    def cleared?(event, version, hook, round)
      scope = RuleCheck.where(workspace_id: event.workspace_id, task_id: event.task_id, rule_version_id: version.id, hook: hook,
        round: round)
      scope = scope.where(subject_kind: "seat", subject_id: event.payload.fetch("seat_id")) if hook == "task.before_claim"
      scope = scope.where(subject_kind: "review", subject_id: event.subject_id) if hook == "task.before_done"
      scope.where(result: CLEARED).or(scope.where.not(overridden_at: nil)).exists?
    end

    def extra_events(row)
      (row.fetch("conditional_events") + row.fetch("side_events")).map { |entry| entry.fetch("event") }
    end

    def side_types
      @side_types ||= begin
        marked = Contract.registry.fetch("event_types").select { |entry| entry["written_as_side_event"] }
          .map { |entry| entry.fetch("type") }
        exceptions = Contract.state_machine.fetch("side_event_exceptions").map { |entry| entry.fetch("event") }
        (marked + exceptions - ROW_ONLY).to_set
      end
    end

    # --- steps and times ---------------------------------------------------------

    def step_findings(workspace_id, after_seq)
      now = Task.connection.select_value("SELECT clock_timestamp()")
      audited_tasks(workspace_id, after_seq).flat_map do |task_id|
        partition(task_id, now).map { |problem| "steps of task #{task_id}: #{problem}" }
      end
    end

    def time_findings(workspace_id, after_seq)
      audited_tasks(workspace_id, after_seq).filter_map do |task_id|
        times = Event.where(workspace_id: workspace_id, task_id: task_id).order(:seq).pluck(:seq, :effective_at)
        back = times.each_cons(2).find { |(_, earlier), (_, later)| later < earlier }
        "task #{task_id}: effective times go backwards at seq #{back.last.first}" if back
      end
    end

    # The tasks with an event after after_seq.
    def audited_tasks(workspace_id, after_seq)
      Event.where(workspace_id: workspace_id).where("seq > ?", after_seq).where.not(task_id: nil).distinct.pluck(:task_id)
    end

    def partition(task_id, now)
      events = Event.where(task_id: task_id).where(type: [ "task.created", *TERMINAL ]).order(:seq).to_a
      created = events.find { |event| event.type == "task.created" }
      ended = events.find { |event| TERMINAL.include?(event.type) }
      steps = steps_of(task_id)
      return [ "the task has no task.created" ] unless created
      return [ "the task has no step" ] if steps.empty?

      problems = []
      first = steps.first
      unless first.opened_at == created.effective_at && (first.opening_event_id == created.id || creator_opening?(created, first))
        problems << "the first step (#{first.kind}) does not open at task.created"
      end
      commands = command_of(steps)
      steps.each_cons(2) do |earlier, later|
        next if earlier.closed_at == later.opened_at && earlier.closing_event_id &&
          commands.fetch(earlier.closing_event_id) == commands.fetch(later.opening_event_id)

        problems << "#{earlier.kind} does not close where #{later.kind} opens"
      end
      open = steps.select { |step| step.closed_at.nil? }
      problems << "#{open.size} steps are open" if open.size > 1
      problems.concat(ending_problems(steps, open, ended))
      problems.concat(steps.filter_map { |step| "#{step.kind} is negative" if step.closed_at && step.closed_at < step.opened_at })
      total = steps.sum { |step| (step.closed_at || now) - step.opened_at }
      lifetime = (ended ? ended.effective_at : now) - created.effective_at
      problems << "the steps sum to #{total} s, the task lived #{lifetime} s" if (total - lifetime).abs > 1e-6
      problems
    end

    # Whether the first step of a task a seat created in Backlog opens at a
    # later event of that same command, at the same time: the creator's
    # Complete contract changed the step in place (Steps.coalescible?).
    def creator_opening?(created, step)
      return false unless created.actor_kind == "seat" && created.command_id && created.payload["state"] == "backlog"

      opener = Event.find_by(id: step.opening_event_id, task_id: created.task_id, command_id: created.command_id,
        at: created.at, effective_at: created.effective_at)
      opener && opener.seq > created.seq && Steps.opens?(step.kind, opener.type)
    end

    def ending_problems(steps, open, ended)
      if ended
        problems = []
        problems << "a step is open after #{ended.type}" if open.any?
        last = steps.last
        unless last.closing_event_id == ended.id && last.closed_at == ended.effective_at
          problems << "the last step (#{last.kind}) does not close at #{ended.type}"
        end
        problems
      else
        open == [ steps.last ] ? [] : [ "the last step is not the one open" ]
      end
    end

    # The command each step's opening and closing event belongs to: its at,
    # which the workspace lock makes one command's own (a waiting command's
    # events written inside it carry another key, RE-3). Within one command a step changes at most once and
    # in place (steps.json), so a step may close at one event of a command
    # and the next open at a later one of the same command (a failed review
    # at the round limit closes review at review.failed and opens wait_owner
    # at hold.opened).
    def command_of(steps)
      ids = steps.flat_map { |step| [ step.opening_event_id, step.closing_event_id ] }.compact
      Event.where(id: ids).pluck(:id, :at).to_h
    end

    def steps_of(task_id)
      rows = TaskStep.where(task_id: task_id).to_a
      seqs = Event.where(id: rows.map(&:opening_event_id)).pluck(:id, :seq).to_h
      rows.sort_by { |row| [ row.opened_at, seqs.fetch(row.opening_event_id, 0) ] }
    end
  end
end
