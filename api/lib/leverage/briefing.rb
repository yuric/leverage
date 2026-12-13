require "digest"

module Leverage
  # The briefing (PRD, The briefing L466-L478; milestone 2 plan EN-6; DB-11):
  # what a seat must read before it works on a task or a review.
  #
  # Its parts, each with a version: the project brief (empty, version 0,
  # while a task has no project), the seat's role file if it has one
  # (RoleFiles, version the release; GA-2) and the task's contract
  # (contract_version), then the rules Gating.briefing_rules returns.
  # While enabled, the ordered list of build commands is a final part,
  # even when empty. Switching off restores the earlier hash (FR-216).
  # Each rule has kind "rule", the rule id and its current version number
  # (milestone 4, L470, L476). The hash is SHA-256 in lower-case hex over
  # Gating::CanonicalJson.dump of the parts as {kind, id, version}, in that
  # order: only a change to a part of this task's briefing changes it, so
  # saving, switching or removing a rule in it does, and nothing else
  # about rules does. General work instructions, the work reference,
  # review notes, answered questions, the builder's question ids, task
  # comments and a builder's Previous runs (TaskRuns, FR-201) are outside
  # it.
  #
  # The answer's rules carry each rule's version id, key, name and text: a
  # model rule's instruction, or an app rule's sentence (Rules::Sentences,
  # milestone 4 plan RD-62), and may_apply for a "let the checker decide"
  # rule.
  #
  # An acknowledgement is kept per seat, per lease and per hash
  # (briefing_acknowledgements), the lease named by the event that granted
  # it: for a builder the latest event of the task that names the seat in
  # task.claimed's seat_id or in a lease_seat_id; for a reviewer the latest
  # review.started of the review by that seat.
  #
  # It reads and writes nothing else: the entries write the rows, and the
  # reads (get_task_briefing, GET /v1/next) call it outside any command.
  module Briefing
    UUID_PATTERN = /[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/
    TAG_SCOPE = /tag-#{UUID_PATTERN}-[1-9][0-9]*/
    BUILDER_QUESTION_KEY = /\Arunner-question-(rework|task|#{UUID_PATTERN}|#{TAG_SCOPE})-#{UUID_PATTERN}\z/
    BUILDER_ACCESS_KEY = /\Arunner-access-(#{TAG_SCOPE})-#{UUID_PATTERN}\z/

    module_function

    # The hash of the briefing the seat would read now.
    #
    # subject - the Task, or the Review a reviewer holds.
    # seat    - the Seat; positional or keyword.
    # review: - the Review, when subject is its Task.
    def hash_for(subject, positional_seat = nil, seat: positional_seat, review: nil)
      task, review = task_and_review(subject, review)
      project = project_for(task)
      parts_hash(task, seat, review, project&.brief_version || 0, build_commands(project))
    end

    # The briefing in the contract's Briefing shape (string keys).
    def for(subject, positional_seat = nil, seat: positional_seat, review: nil)
      task, review = task_and_review(subject, review)
      rules = briefing_rules(task, seat, review)
      project = project_for(task)
      brief_version = project&.brief_version || 0
      commands = build_commands(project)
      role_file = RoleFiles.text(seat.role) if Roles.role_file?(seat.role)
      work_rules = Roles.work_rules(seat.role, review ? "reviewer" : "builder")
      {
        "hash" => parts_hash(task, seat, review, brief_version, commands),
        "build_commands_enabled" => !commands.nil?,
        "build_commands" => commands || [],
        **(review&.snapshot_hash ? { "review_snapshot_hash" => review.snapshot_hash } : {}),
        **(review ? {} : builder_requests(task, seat)),
        "versions" => {
          "rule_version_ids" => rules.map { |rule| rule.fetch("rule_version_id") },
          "brief_version" => brief_version,
          "role_file_version" => (RoleFiles.version if role_file),
          "contract_version" => task.contract_version
        },
        "rules" => rules,
        "brief" => Projects.brief(project),
        "role_file" => role_file,
        **(work_rules ? { "work_rules" => work_rules } : {}),
        "contract" => contract(task),
        "answers" => answers(task),
        "tags" => Reads::TaskTags.new(task.workspace_id, [ task ]).briefing(task),
        "comments" => Comments.for_task(task),
        **(review ? {} : { "previous_runs" => TaskRuns.previous_for(task, seat, :seat) })
      }
    end

    # The same; the name the agent reads call it by.
    def build(subject, positional_seat = nil, seat: positional_seat, review: nil)
      self.for(subject, seat: seat, review: review)
    end

    # The contract's BriefingResponse: the briefing, the work reference and,
    # for the builder, the notes of the task's failed reviews, oldest first
    # (Q-9). A reviewer's briefing has none.
    def response(subject, positional_seat = nil, seat: positional_seat, review: nil)
      task, review = task_and_review(subject, review)
      notes = review ? [] : review_notes(task)
      { "briefing" => self.for(task, seat: seat, review: review), "work_reference" => work_reference(task, review: review),
        "review_notes" => notes }
    end

    # A reviewer of a task with Deploy a live app reads the work snapshot (FR-173).
    def work_reference(task, review: nil)
      review&.snapshot_path || task.work_reference
    end

    # The notes of the task's failed reviews, oldest round first. A review
    # failed by a rule at "when the review has passed" (failed_rule_check_id)
    # carries, after the reviewer's notes, the rule's name, as the version
    # the check ran against names it, and the check's reason (milestone 4
    # plan RD-38). Both are content the runner quotes, never instructions.
    def review_notes(task)
      reviews = Review.where(workspace_id: task.workspace_id, task_id: task.id, verdict: "failed").order(:round, :created_at)
      failed = failed_rule_notes(task, reviews.filter_map(&:failed_rule_check_id))
      reviews.map do |review|
        notes = [ review.notes.presence, failed[review.failed_rule_check_id] ].compact.join("\n\n").presence || review.notes
        { "review_id" => review.id, "round" => review.round, "notes" => notes }
      end
    end

    # The event that granted the seat its latest lease on the task (a
    # builder) or on the review (a reviewer), or nil.
    def lease_event(subject, positional_seat = nil, seat: positional_seat, review: nil)
      task, review = task_and_review(subject, review)
      events = Event.where(workspace_id: task.workspace_id, task_id: task.id)
      if review
        events.where(type: "review.started", subject_kind: "review", subject_id: review.id, actor_id: seat.id)
          .order(:seq).last
      else
        events.where("(type = ? AND payload ->> 'seat_id' = ?) OR payload ->> 'lease_seat_id' = ?",
          Leases::BUILDER_GRANT, seat.id, seat.id).order(:seq).last
      end
    end

    # Whether the seat has acknowledged the briefing under its latest lease:
    # :current (this hash), :changed (only another hash, L474) or :missing
    # (none under this lease, L473).
    def acknowledgement(subject, positional_seat = nil, seat: positional_seat, review: nil)
      task, review = task_and_review(subject, review)
      lease = lease_event(task, seat: seat, review: review)
      return :missing unless lease

      hashes = BriefingAcknowledgement.where(workspace_id: task.workspace_id, seat_id: seat.id, task_id: task.id,
        review_id: review&.id, lease_event_id: lease.id).pluck(:briefing_hash)
      return :missing if hashes.empty?

      hashes.include?(hash_for(task, seat: seat, review: review)) ? :current : :changed
    end

    def build_commands(project)
      project&.build_commands || [] if BuildCommands.enabled?
    end

    def parts_hash(task, seat, review, brief_version, commands)
      inputs = parts(task, seat, review, brief_version)
      inputs << { "kind" => "build_commands", "commands" => commands } if commands
      Digest::SHA256.hexdigest(Gating::CanonicalJson.dump(inputs))
    end

    # The parts the hash covers, in order.
    def parts(task, seat, review, brief_version)
      parts = [ { "kind" => "brief", "id" => task.project_id, "version" => brief_version } ]
      if Roles.role_file?(seat.role)
        parts << { "kind" => "role_file", "id" => seat.role, "version" => RoleFiles.version }
      end
      parts << { "kind" => "contract", "id" => task.id, "version" => task.contract_version }
      parts.concat(rule_parts(task, seat, review))
      TaskTags.blockers(task).order(:id).pluck(:id, :revision, :target_task_id, :statement).each do |id, revision, target, statement|
        parts << { "kind" => "blocked", "id" => id, "version" => revision, "target_task_id" => target, "statement" => statement }
      end
      parts
    end

    def rule_parts(task, seat, review)
      Gating.briefing_rules(task_id: task.id, seat_id: seat.id, review_id: review&.id)
        .map { |part| { "kind" => part.kind.to_s, "id" => part.id, "version" => part.version } }
    end

    # The briefing's rules in the contract's BriefingRule shape, in the
    # order Gating.briefing_rules gives them.
    def briefing_rules(task, seat, review)
      parts = Gating.briefing_rules(task_id: task.id, seat_id: seat.id, review_id: review&.id)
      return [] if parts.empty?

      versions = RuleVersion.where(workspace_id: task.workspace_id, rule_id: parts.map(&:id))
        .index_by { |version| [ version.rule_id, version.version ] }
      parts.map do |part|
        version = versions.fetch([ part.id, part.version ])
        { "rule_id" => part.id, "rule_version_id" => version.id, "key" => version.key, "name" => version.name,
          "instruction" => version.checker == "app" ? Rules::Sentences.for(version) : version.instruction,
          "may_apply" => part.may_apply }
      end
    end

    # "<rule name>: <reason>" for each failed rule check, by its id.
    def failed_rule_notes(task, check_ids)
      return {} if check_ids.empty?

      checks = RuleCheck.where(workspace_id: task.workspace_id, id: check_ids).to_a
      names = RuleVersion.where(id: checks.map(&:rule_version_id)).pluck(:id, :name).to_h
      checks.to_h { |check| [ check.id, "#{names[check.rule_version_id]}: #{check.reason.presence || "No reason given."}" ] }
    end

    def project_for(task)
      task.project_id && Project.find_by(id: task.project_id, workspace_id: task.workspace_id)
    end

    # The current answers are shared with a question job's earlier answers.
    def answers(task)
      Question.where(workspace_id: task.workspace_id, task_id: task.id, outcome: "answered")
        .order(:asked_at, :id).map do |question|
        { "text" => question.text.to_s, "answer" => question.answer.to_s, "basis" => question.basis }
      end
    end

    # The runner's question keys name the work it was trying to finish.
    # Find them in events because an owner hold can outlast command receipts.
    def builder_requests(task, seat)
      return {} unless task.holder_seat_id == seat.id

      lease = lease_event(task, seat: seat)
      return {} unless lease

      questions = {}
      access = Set.new
      Event.where(workspace_id: task.workspace_id, task_id: task.id, actor_kind: "seat", actor_id: seat.id)
        .where("seq > ?", lease.seq)
        .where("(type = 'question.asked' AND command_id LIKE 'runner-question-%') OR " \
               "(type = 'hold.opened' AND payload->>'reason' = 'access' AND command_id LIKE 'runner-access-%')")
        .order(:seq).pluck(:command_id, :subject_id).each do |key, id|
          if (question = BUILDER_QUESTION_KEY.match(key))
            questions[question[1]] ||= id
          elsif (request = BUILDER_ACCESS_KEY.match(key))
            access << request[1]
          end
        end
      result = {}
      result["builder_questions"] = questions unless questions.empty?
      result["builder_tag_access"] = access.to_a unless access.empty?
      result
    end

    # The contract part (IF-25): the title, the details, the criteria in
    # order with their evidence, and the outward actions.
    def contract(task)
      criteria = Criterion.where(workspace_id: task.workspace_id, task_id: task.id, removed_at: nil).order(:position).to_a
      evidence = Evidence.where(workspace_id: task.workspace_id, criterion_id: criteria.map(&:id)).order(:created_at, :id)
        .group_by(&:criterion_id)
      {
        "contract_version" => task.contract_version,
        "title" => task.title.to_s,
        "details" => task.details,
        "criteria" => criteria.map { |criterion| criterion_json(criterion, evidence.fetch(criterion.id, [])) },
        "actions" => actions(task)
      }
    end

    def actions(task)
      rows = Action.where(workspace_id: task.workspace_id, task_id: task.id).order(:position).to_a
      return [] if rows.empty?

      events = Event.where(workspace_id: task.workspace_id, task_id: task.id)
      history = events.where(subject_kind: "action", subject_id: rows.map(&:id), type: %w[action.approved action.stopped])
        .order(:seq).index_by { |event| [ event.subject_id, event.type ] }
      stop_causes = rows.filter_map do |row|
        history[[ row.id, "action.stopped" ]]&.cause_id if row.state == "stopped"
      end
      checks = events.where(id: stop_causes, type: "check.finished", subject_kind: "rule_check")
        .where("payload ->> 'result' = ?", "failed").pluck(:id, :subject_id).to_h
      rows.map { |row| action_json(row, history, checks) }
    end

    def action_json(row, history, checks)
      approval = history[[ row.id, "action.approved" ]]
      stop = history[[ row.id, "action.stopped" ]] if row.state == "stopped"
      { "id" => row.id, "task_id" => row.task_id, "kind" => row.kind, "description" => row.description.to_s,
        "state" => row.state, "approved_by_kind" => row.approved_by_kind, "approved_by_id" => row.approved_by_id,
        "approved_at" => approval&.at&.utc&.iso8601(6), "position" => row.position,
        "stopped_by_rule_check_id" => checks[stop&.cause_id] }.merge(AgentActions.read_fields(row))
    end

    def criterion_json(criterion, evidence)
      {
        "id" => criterion.id, "task_id" => criterion.task_id, "position" => criterion.position,
        "text" => criterion.text.to_s, "kind" => criterion.kind, "state" => criterion.state,
        "passed_at" => criterion.passed_at&.utc&.iso8601(6), "passed_by_seat_id" => criterion.passed_by_seat_id,
        "evidence" => evidence.map do |row|
          { "id" => row.id, "criterion_id" => row.criterion_id, "kind" => row.kind, "value" => row.value.to_s }
        end
      }
    end

    def task_and_review(subject, review)
      return [ Task.find_by!(workspace_id: subject.workspace_id, id: subject.task_id), subject ] if subject.is_a?(Review)

      [ subject, review ]
    end

    private_class_method :parts, :parts_hash, :build_commands, :rule_parts, :briefing_rules, :failed_rule_notes, :criterion_json,
      :task_and_review, :project_for, :action_json
  end
end
