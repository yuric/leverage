require "test_helper"

# Every path that completes a task does the same (ADR 0015; PRD Lifecycle,
# "Report action done", "Waive action", "Mark action done", "Record deploy
# receipt", "Review passes, no outward action"; FR-144, FR-223): the task
# is Done with no holder and no lease, its builder kept and no resume
# pending; task.done is written once with an empty payload; each open
# Blocked tag naming the task resolves with named_task_done and that
# event; then each queued or claimed question job is withdrawn. task.done
# has the command's actor and key, and the cause the command was given.
class FinishingCompleteTest < ActiveSupport::TestCase
  T = Leverage::Transitions
  KEY_ID = "hosting-finishing-complete-key".freeze
  KEY = OpenSSL::PKey::EC.generate("prime256v1")

  setup do
    @scenario = Scenario.new
    @builder = @scenario.seat
    @reviewer = @scenario.seat(role: "reviewer")
  end

  test "a passing review with no outward action completes the task" do
    task = @scenario.task(state: "in_review", builder: @builder, reviewer: @reviewer)
    tag, job = dependents(task)
    review = @scenario.review(task, reviewer: @reviewer)
    assert seat("acknowledge_review_briefing", @reviewer, "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: @reviewer, review: review)).completed?

    written = writing do
      assert seat("pass_review", @reviewer, "id" => review.id, "verdict" => "passed",
        "failed_criteria" => [], "notes" => "Sample review", "tokens" => 0, "spend" => 0).completed?
    end

    assert_completed_task(task, written, after: "review.passed", tag: tag, job: job, actor: [ "seat", @reviewer.id ])
    assert_equal "cost.reported", written.last.type
  end

  # A model check at task.before_done makes the pass wait (SM-6); its
  # passing result completes the pass as the reviewer's own command
  # (Context#as_requester), caused by the check.finished.
  test "a passing review that waited on its gate completes the task as the reviewer" do
    orchestrator = @scenario.orchestrator
    task = @scenario.task(state: "in_review", builder: @builder, reviewer: @reviewer)
    @scenario.rule(hook: "task.before_done")
    Leverage::Gating.implementation = Leverage::Rules::Engine.new
    review = @scenario.review(task, reviewer: @reviewer)
    assert seat("acknowledge_review_briefing", @reviewer, "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: @reviewer, review: review)).completed?
    assert_equal :pending, seat("pass_review", @reviewer, "id" => review.id, "verdict" => "passed",
      "failed_criteria" => [], "notes" => "Sample review", "tokens" => 0, "spend" => 0).outcome
    pass_key = @key
    check_job = seat("claim_job", orchestrator).result.fetch("job_id")
    assert_equal "in_review", task.reload.state
    tag, job = dependents(task)

    written = writing do
      assert seat("submit_job_result", orchestrator, "id" => check_job, "tokens" => 0, "spend" => 0,
        "result" => { "result" => "passed", "reason" => "Sample reason" }).completed?
    end

    finished = written.find { |event| event.type == "check.finished" }
    assert_completed_task(task, written, after: "review.passed", tag: tag, job: job, actor: [ "seat", @reviewer.id ],
      key: pass_key, cause: finished.id)
  end

  test "reporting the last action done completes the task" do
    task = @scenario.finishing_task(builder: @builder, reviewer: @reviewer, actions: [ { kind: "send", state: "approved" } ])
    action = Action.find_by!(task_id: task.id)
    acknowledge(task)
    assert seat("start_action", @builder, "id" => task.id, "aid" => action.id).completed?
    tag, job = dependents(task)
    # A hold lifted under the existing lease (Holds.mark_resume).
    task.update_columns(resume_pending_since: @scenario.database_now)

    written = writing { assert seat("report_action_done", @builder, "id" => task.id, "aid" => action.id).completed? }

    assert_completed_task(task, written, after: "action.reported_done", tag: tag, job: job, actor: [ "seat", @builder.id ])
  end

  test "waiving the last action completes the task through settle" do
    task = @scenario.finishing_task(builder: @builder, reviewer: @reviewer, actions: [ { kind: "send", state: "approved" } ])
    action = Action.find_by!(task_id: task.id)
    assert_equal @builder.id, task.holder_seat_id
    tag, job = dependents(task)
    task.update_columns(resume_pending_since: @scenario.database_now)

    written = writing { assert owner("waive_action", action).completed? }

    assert_completed_task(task, written, after: "action.waived", tag: tag, job: job, actor: [ "owner", @scenario.owner.id ])
  end

  test "marking the last unconfirmed action done completes the task through settle" do
    task = @scenario.finishing_task(builder: @builder, reviewer: @reviewer, actions: [ { kind: "send", state: "started" } ])
    action = Action.find_by!(task_id: task.id)
    assert seat("release", @builder, "id" => task.id, "reason" => "unable_to_continue").completed?
    assert_equal [ "action_unconfirmed" ], Leverage::Holds.open_holds(task).map(&:reason)
    tag, job = dependents(task)
    # A lease the completion must end: release ended the builder's, so
    # this one is set here.
    task.update_columns(lease_due_at: @scenario.database_now + 600)

    written = writing { assert owner("mark_action_done", action).completed? }

    assert_completed_task(task, written, after: "hold.closed", tag: tag, job: job, actor: [ "owner", @scenario.owner.id ])
  end

  test "a valid receipt for the last open action completes the task" do
    @scenario.live_helper
    task = @scenario.finishing_task(builder: @builder, reviewer: @reviewer, actions: [ { kind: "deploy", state: "started" } ])
    action = Action.find_by!(task_id: task.id)
    HelperRequest.create!(workspace_id: task.workspace_id, kind: Leverage::HostedApps::DEPLOY_APP, state: "queued",
      requested_at: Time.current, params: { "task_id" => task.id, "action_id" => action.id,
                                            "image_digest" => action.image_digest, "snapshot_hash" => "cd" * 32 })
    tag, job = dependents(task)
    # A paused lease the completion must end: the builder's part ended
    # its own (FR-179), so this one is set here.
    task.update_columns(lease_due_at: nil, lease_time_left_while_paused: 300)

    written = writing do
      Leverage::DeployReceipts.with_keys(KEY_ID => KEY.public_to_pem) do
        assert helper("record_deploy_receipt", "id" => action.id, "receipt" => receipt(task, action)).completed?
      end
    end

    helper = ::Helper.find_by!(workspace_id: @scenario.workspace_id)
    assert_completed_task(task, written, after: "action.reported_done", tag: tag, job: job, actor: [ "app", helper.id ])
  end

  # FR-179: with Deploy a live app started, waiving the last other action
  # leaves the task Finishing for the receipt. Settle finishes the
  # builder's part: its lease ends and no seat holds the task.
  test "waiving the last action but a started deploy finishes the builder's part, not the task" do
    task = @scenario.finishing_task(builder: @builder, reviewer: @reviewer, actions: [ { kind: "deploy", state: "started" },
                                                                                       { kind: "send", state: "approved" } ])
    deploy, other = Action.where(task_id: task.id).order(:position).to_a
    assert_equal @builder.id, task.holder_seat_id
    assert_not_nil task.lease_due_at

    written = writing { assert owner("waive_action", other).completed? }

    assert_not_includes written.map(&:type), "task.done"
    assert_equal [ "waived", "started" ], [ other.reload.state, deploy.reload.state ]
    assert_equal [ "finishing", @builder.id, nil, nil, nil, nil ], task.reload.attributes.values_at("state",
      "builder_seat_id", "holder_seat_id", "lease_due_at", "lease_time_left_while_paused", "resume_pending_since")
  end

  # Settle, Report action done, Record deploy receipt and Review passes
  # with no outward action ask Actions the one question: is any action
  # left that is not done or waived.
  test "one decision says whether a task has an action left" do
    task = @scenario.finishing_task(builder: @builder, reviewer: @reviewer, actions: [ { kind: "send", state: "started" },
                                                                                       { kind: "publish", state: "approved" } ])
    first, other = Action.where(task_id: task.id).order(:position).to_a
    states = %w[contracted requested awaiting_build approved started stopped revoked done waived]
    states.product(states).each do |mine, theirs|
      first.update_columns(state: mine)
      other.update_columns(state: theirs)
      resolved = Leverage::Actions::RESOLVED

      assert_equal resolved.include?(theirs), Leverage::Actions.last_open?(first), [ mine, theirs ].inspect
      assert_equal resolved.include?(mine) && resolved.include?(theirs), Leverage::Actions.all_resolved?(task),
        [ mine, theirs ].inspect
    end
  end

  private

  # An open Blocked tag on another task naming this one, and a queued
  # question job of this task.
  def dependents(task)
    other = @scenario.task(state: "ready")
    tag = TaskTag.create!(workspace_id: task.workspace_id, task_id: other.id, kind: "blocked", target_task_id: task.id,
      added_by_kind: "owner", added_at: @scenario.database_now)
    question = @scenario.question(task, blocking: false, asking_seat: @builder)
    [ tag, @scenario.job(kind: "question", task: task, target: question) ]
  end

  # key: the command's key, the last one sent unless named. cause: the
  # cause the command was given, none for a command sent directly.
  def assert_completed_task(task, written, after:, tag:, job:, actor:, key: @key, cause: nil)
    done = written.select { |event| event.type == "task.done" }
    assert_equal 1, done.size, written.map(&:type).inspect
    done = done.sole
    assert_equal [ task.id, {} ], [ done.task_id, done.payload ]
    assert_equal [ *actor, key, cause ], done.attributes.values_at("actor_kind", "actor_id", "command_id", "cause_id")
    types = written.map(&:type)
    assert_operator types.rindex(after), :<, types.index("task.done"), types.inspect

    resolved = written.find { |event| event.type == "task.tag_resolved" }
    withdrawn = written.find { |event| event.type == "job.withdrawn" }
    assert_operator types.index("task.done"), :<, written.index(resolved), types.inspect
    assert_operator written.index(resolved), :<, written.index(withdrawn), types.inspect
    assert_equal done.id, resolved.cause_id
    assert_equal [ "resolved", "named_task_done", done.id ],
      tag.reload.values_at(:state, :resolution_source, :resolution_event_id)
    assert_equal [ "withdrawn", job.id ], [ job.reload.state, withdrawn.subject_id ]

    assert_equal [ "done", @builder.id, nil, nil, nil, nil ], task.reload.attributes.values_at("state", "builder_seat_id",
      "holder_seat_id", "lease_due_at", "lease_time_left_while_paused", "resume_pending_since")
  end

  def writing
    before = Event.where(workspace_id: @scenario.workspace_id).maximum(:seq)
    yield
    Event.where(workspace_id: @scenario.workspace_id).where("seq > ?", before).order(:seq).to_a
  end

  def receipt(task, action)
    Leverage::DeployReceipts.sign({ "key_id" => KEY_ID, "grant_id" => action.grant_id.to_s,
      "address" => "https://made-up.apps.example", "image_digest" => action.image_digest.to_s, "action_id" => action.id,
      "task_id" => task.id, "workspace_id" => task.workspace_id, "signed_at" => Time.current.utc.iso8601(3) }, KEY)
  end

  def acknowledge(task)
    assert seat("acknowledge_briefing", @builder, "id" => task.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: @builder)).completed?
  end

  def owner(command, target, params = {}) = apply(command, "owner", @scenario.owner, params.merge("id" => target.id))

  def seat(command, caller, params = {}) = apply(command, "seat", caller, params)

  def helper(command, params) = apply(command, "helper", ::Helper.find_by!(workspace_id: @scenario.workspace_id), params)

  def apply(command, kind, caller, params)
    @key = SecureRandom.uuid
    T.apply(T::Request.new(command: command, workspace_id: @scenario.workspace_id, caller_kind: kind, caller_id: caller.id,
      key: @key, request_hash: Digest::SHA256.hexdigest(params.to_json), params: params))
  end
end
