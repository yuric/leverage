require "securerandom"

# Hand-built logs for the Analytics read's definitions (FR-155 to FR-169):
# events, steps, rule checks and the rows they name, each at a time the
# test chooses, written straight to their tables so a figure's expected
# value can be worked out by hand. The engine is not run, so nothing here
# proves the engine writes such logs; the golden traces do that
# (test/queries/analytics_traces_test.rb).
#
# The workspace, its owner, seats, credentials, projects and rules come from
# Scenario, whose own events are written at the database's now. Times given
# here are Time values; t(...) reads an ISO 8601 UTC text.
class AnalyticsWorld
  attr_reader :scenario

  def initialize(scenario = Scenario.new)
    @scenario = scenario
  end

  def workspace_id = scenario.workspace_id
  def owner = scenario.owner

  def self.t(text) = Time.iso8601(text)

  # One event, with the next seq. task: sets task_id, project_id and round.
  def event(type, at:, task: nil, actor: nil, subject: nil, payload: {}, round: nil, project_id: :task,
            command_id: nil, recorded_at: nil)
    workspace = Workspace.find(workspace_id)
    seq = workspace.last_seq + 1
    actor_kind, actor_id = actor_of(actor)
    subject_kind, subject_id = subject
    row = Event.create!(id: SecureRandom.uuid, workspace_id: workspace_id, seq: seq, at: recorded_at || at, effective_at: at,
      type: type, schema_version: schema_version(type), actor_kind: actor_kind, actor_id: actor_id,
      project_id: project_id == :task ? task&.project_id : project_id, task_id: task&.id,
      round: task ? (round || 0) : nil, subject_kind: subject_kind, subject_id: subject_id,
      command_id: command_id, payload: payload)
    workspace.update_columns(last_seq: seq)
    row
  end

  # A task with its task.created event. ideas: true adds it to Ideas.
  def task(at:, state: "backlog", project: nil, ideas: false, title: "A made-up task", actor: :owner, gallery: nil,
           content_deleted: false)
    task = Task.create!(id: SecureRandom.uuid, workspace_id: workspace_id, project_id: project&.id, title: title,
      state: state, content_deleted_at: (at if content_deleted))
    event("task.created", at: at, task: task, actor: actor,
      payload: { state: ideas ? "ideas" : "backlog", added_action_ids: [], imaginarium_entry: gallery,
                 added_criterion_ids: [] })
    task
  end

  # One step row. to: nil leaves it open.
  def step(task, kind, from, to, seat: nil, subject: nil, cause_kind: nil, cause_rule: nil, round: 0)
    opening = Event.where(task_id: task.id).order(:seq).first
    subject_kind, subject_id = subject
    TaskStep.create!(workspace_id: workspace_id, task_id: task.id, round: round, kind: kind,
      step_class: step_class(kind), subject_kind: subject_kind, subject_id: subject_id, seat_id: seat&.id,
      cause_kind: cause_kind, cause_rule_id: cause_rule&.id, opened_at: from, closed_at: to,
      opening_event_id: opening.id, closing_event_id: (opening.id if to))
  end

  def step_class(kind)
    case kind
    when "check" then "rule_check"
    when "draft", "briefing", "build", "finish", "review", "rework" then "working"
    else "waiting"
    end
  end

  def criterion(task, text: "A made-up criterion", position: 1)
    Criterion.create!(workspace_id: workspace_id, task_id: task.id, position: position, text: text, kind: "build")
  end

  def review_row(task, round:, reviewer:, failed_rule_check: nil)
    Review.create!(workspace_id: workspace_id, task_id: task.id, round: round, reviewer_seat_id: reviewer&.id,
      failed_rule_check_id: failed_rule_check&.id, verdict: "passed", notes: "Made-up reviewer notes")
  end

  def hold(task, reason:, at:, closed: nil, rule: nil, check: nil)
    Hold.create!(workspace_id: workspace_id, task_id: task.id, project_id: task.project_id, reason: reason,
      rule_id: rule&.id, rule_check_id: check&.id, opened_at: at, closed_at: closed, opened_by_kind: "app")
  end

  # A rule check with its attempts: [[queued, started, finished, job], ...].
  def check(task, rule:, created: nil, attempts: [], result: "passed", hook: "task.before_ready", project: :task,
            pending: nil, overridden: nil)
    version = RuleVersion.find_by!(rule_id: rule.id, version: rule.current_version)
    created ||= attempts.dig(0, 0)
    check = RuleCheck.create!(workspace_id: workspace_id, task_id: task&.id,
      project_id: project == :task ? task&.project_id : project&.id, rule_id: rule.id, rule_version_id: version.id,
      hook: hook, round: (0 if task), input_hash: SecureRandom.hex(8), result: result, pending_transition_id: pending,
      overridden_at: overridden, created_at: created)
    attempts.each_with_index do |(queued, started, finished, job), index|
      RuleCheckAttempt.create!(workspace_id: workspace_id, rule_check_id: check.id, attempt_number: index + 1,
        queued_at: queued, started_at: started, finished_at: finished, job_id: job&.id)
    end
    check
  end

  def job(kind:, task: nil, project: nil, at:)
    Job.create!(workspace_id: workspace_id, kind: kind, task_id: task&.id, project_id: project&.id || task&.project_id,
      target_kind: task ? "task" : "project", target_id: task&.id || project&.id || SecureRandom.uuid,
      seat_role: "orchestrator", state: "finished", queued_at: at)
  end

  # A cost.reported for building (subject nil), a review or a job.
  def cost(at:, tokens:, spend:, task: nil, actor: nil, subject: nil, project_id: :task)
    event("cost.reported", at: at, task: task, actor: actor, subject: subject, project_id: project_id,
      payload: { tokens: tokens, spend: spend, run_ceiling_reached: false })
  end

  def inbox(kind:, about:, at:, resolved: nil)
    about_kind, about_id = about
    InboxItem.create!(workspace_id: workspace_id, kind: kind, about_kind: about_kind, about_id: about_id, choices: [],
      facts: {}, state: resolved ? "resolved" : "open", opened_at: at, resolved_at: resolved)
  end

  private

  def actor_of(actor)
    case actor
    when :owner, nil then [ "owner", owner.id ]
    when :app then [ "app", nil ]
    when Seat then [ "seat", actor.id ]
    else actor
    end
  end

  def schema_version(type)
    type == "task.created" ? 3 : 1
  end

  # Each task's whole step time by kind, Time in Ideas included, over All
  # time at as_of: task id => { kind => seconds }. A test-only sum over the
  # read's own psteps, to hold its step arithmetic to TaskTimeline's; the
  # step_kind drill-down lists the part after Time in Ideas only.
  def self.lifetime_by_kind(workspace_id, as_of:)
    query = Leverage::Reads::Analytics::Query.new(workspace_id, period: "all_time", time_zone: "UTC", project_id: nil,
      as_of_seq: nil, as_of: as_of)
    query.rows(<<~SQL).each_with_object(Hash.new { |hash, key| hash[key] = {} }) do |row, sums|
      WITH #{query.tasks_cte}, #{query.steps_cte}
      SELECT task_id, kind, sum(work_us + ideas_us) / 1000000.0 AS seconds FROM psteps
      GROUP BY task_id, kind HAVING sum(work_us + ideas_us) > 0
    SQL
      sums[row.fetch("task_id")][row.fetch("kind")] = row.fetch("seconds").to_f
    end
  end
end
