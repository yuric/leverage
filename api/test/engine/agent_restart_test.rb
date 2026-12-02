require "test_helper"
require_relative "entries/jobs_support"

class AgentRestartTest < ActiveSupport::TestCase
  include JobsSupport

  setup do
    use_scenario
    @seat = running_seat
    @setup_seq = scenario.workspace.reload.last_seq
  end

  test "the sweep queues three starts at 60, 300 and 900 seconds, then gives up once" do
    assert_completed(stop)
    [ 60, 300, 900 ].each_with_index do |delay, index|
      assert_in_delta delay, @seat.reload.run_restart_due_at - scenario.database_now, 2
      assert_empty restart_events.drop(index), "no restart before the delay"
      sweep
      assert_equal index, restart_events.size

      @seat.update_columns(run_restart_due_at: scenario.database_now - 1)
      sweep
      start = starts.last
      event = restart_events.last
      assert_equal [ @seat.id, @seat.credential_id ], [ start.seat_id, start.credential_id ]
      assert_equal [ @seat.id, start.id ], event.payload.values_at("seat_id", "helper_request_id")
      assert_nil event.command_id
      assert_completed(stop) # A second report for the same failed run.
      sweep
      assert_equal index + 1, starts.size
      assert_equal start.id, @seat.reload.run_restart_request_id

      started(start)
      assert_completed(stop)
    end

    exhausted = Event.find_by!(workspace_id: scenario.workspace_id, type: "seat.run_restart_exhausted")
    assert_equal [ @seat.id, item.id ], exhausted.payload.values_at("seat_id", "inbox_item_id")
    assert_equal %w[start open_agents other], item.choices
    assert_equal [ "seat", @seat.id ], [ item.about_kind, item.about_id ]
    assert_completed(stop)
    sweep
    assert_equal 3, starts.size
    assert_equal 1, items.count
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
  end

  test "three ten-minute runs without completed work exhaust the restart count" do
    exhaust do |attempt|
      @seat.update_columns(run_started_at: scenario.database_now - 600)
      sweep unless attempt == 1 # Also cover a stop before the sweep sees the long run.
      assert_equal attempt + 1, @seat.reload.run_restart_attempts
    end
    assert_equal 3, @seat.reload.run_restart_attempts
    assert_empty reset_events
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
  end

  test "stopped, limited and signed-out runs do not enter the error restart path" do
    %w[stopped limit signed_out].each do |reason|
      @seat = running_seat
      assert_completed(stop(reason))
      assert_nil @seat.reload.run_restart_due_at
    end
    sweep
    assert_empty restart_events
    assert_empty items
  end

  test "an idle run that hits a limit uses handoff and preserves the count" do
    restart
    @seat.update_columns(run_started_at: scenario.database_now - 600)
    task = scenario.task(state: "working", builder: @seat)
    at = scenario.database_now

    assert_completed(helper_command("report_limit", { "id" => @seat.credential_id, "credential_id" => @seat.credential_id,
      "seat_id" => @seat.id, "task_id" => task.id, "window" => "five_hour",
      "observed_at" => at.iso8601, "reset_at" => (at + 600).iso8601 }))

    assert_equal [ 1, "limit", nil ], @seat.reload.attributes.values_at("run_restart_attempts", "run_stop_reason", "run_restart_due_at")
    assert_equal 1, restart_events.size
    assert Hold.exists?(task_id: task.id, reason: "credential_limit", closed_at: nil)
  end

  test "owner Stop excludes even a concurrent error report" do
    assert_completed(owner_command("stop_seat", { "id" => @seat.id }))
    assert_completed(stop)
    sweep
    assert_nil @seat.reload.run_restart_due_at
    assert_empty restart_events
  end

  test "paused seats and Working tasks waiting on a credential postpone restart" do
    assert_completed(stop)
    force_due
    @seat.update_columns(paused: true)
    sweep
    assert_empty restart_events

    @seat.update_columns(paused: false)
    task = scenario.task(state: "working", builder: @seat)
    credential = Credential.find(@seat.credential_id)
    scenario.limit_credential(credential, reset_at: scenario.database_now + 3600)
    hold = scenario.hold(task, reason: "credential_limit", item: false, credential: credential)
    sweep
    assert_empty starts
    assert_empty restart_events

    credential.update_columns(limited_until: scenario.database_now - 1)
    sweep
    assert hold.reload.closed_at
    assert_equal task.id, starts.sole.params.fetch("task_id")
    assert_empty restart_events, "the hold's close starts the run through handoff"
  end

  test "Start, Stop, disabling and removing each close the item" do
    { "start_seat" => {}, "stop_seat" => {}, "change_seat" => { "enabled" => false }, "remove_seat" => {} }.each do |command, params|
      @seat = running_seat
      exhaust
      assert_completed(owner_command(command, params.merge("id" => @seat.id)))
      assert_equal "resolved", items.sole.state, command
      assert_equal(command == "start_seat" ? 0 : 3, @seat.reload.run_restart_attempts, command)
    end
  end

  test "a run started by another path resolves the item when it passes a criterion" do
    exhaust
    started(queue_request("start_seat", seat: @seat))
    @seat.update_columns(run_started_at: scenario.database_now - 600)
    sweep
    assert_equal "open", item.state

    task = building
    check_reset("criterion.passed") { pass_criterion(task) }
    assert_equal "resolved", items.sole.state
  end

  test "a completed criterion resets the count even before the helper reports the launch" do
    request = restart(report_started: false)
    task = building
    check_reset("criterion.passed") { pass_criterion(task) }
    started(request, issue_token: false)
    assert_completed(stop)
    assert_in_delta 60, @seat.reload.run_restart_due_at - scenario.database_now, 2
  end

  test "an accepted submission resets the count" do
    started
    task = building
    assert_completed(pass_criterion(task))
    restart

    check_reset("task.submitted") { submit(task) }
    assert_completed(stop)
    assert_in_delta 60, @seat.reload.run_restart_due_at - scenario.database_now, 2
  end

  test "a gated submission resets the count only if the same run requested it" do
    [ false, true ].each do |replaced|
      @seat = running_seat
      started
      task = building
      assert_completed(pass_criterion(task))
      restart
      rule = model_rule(hook: "task.before_submit")
      acknowledge(task)
      assert_equal :pending, submit(task).outcome
      assert_equal 1, @seat.reload.run_restart_attempts
      check = RuleCheck.find_by!(task_id: task.id, rule_id: rule.id)
      if replaced
        assert_completed(stop)
        force_due
        sweep
        started(starts.last)
      end

      checker = own_seat(role: "orchestrator")
      job = job_of(check)
      assert_completed(claim_job(checker))
      assert_completed(submit_result(checker, job, { "result" => "passed", "reason" => "The submission meets the rule." }))

      assert_equal "in_review", task.reload.state
      assert_equal(replaced ? 2 : 0, @seat.reload.run_restart_attempts)
      assert_equal(replaced ? 0 : 1, reset_events.where(subject_id: @seat.id).count)
      assert_empty Leverage::Replay.diff(scenario.workspace_id)
      assert_completed(owner_command("disable_rule", { "id" => rule.id }))
    end
  end

  %w[passed failed].each do |verdict|
    test "a #{verdict} verdict resets the reviewer's count" do
      @seat = running_seat(role: "reviewer")
      restart
      task = scenario.task(state: "in_review")
      review = scenario.review(task, reviewer: @seat)
      assert_completed(seat_command(@seat, "acknowledge_review_briefing",
        { "id" => review.id, "briefing_hash" => Leverage::Briefing.hash_for(task, seat: @seat, review: review) }))
      criteria = verdict == "failed" ? [ Criterion.find_by!(task_id: task.id, kind: "build").id ] : []

      check_reset("review.#{verdict}") do
        seat_command(@seat, verdict == "passed" ? "pass_review" : "fail_review",
          { "id" => review.id, "verdict" => verdict, "failed_criteria" => criteria, "notes" => "Sample verdict.",
            "tokens" => 0, "spend" => 0 })
      end
    end
  end

  test "an accepted job result resets the seat that finished it, including a question passed on" do
    @seat = running_seat(role: "orchestrator")
    restart
    task = scenario.task(state: "working")
    question = scenario.question(task)
    job = scenario.job(kind: "question", task: task, target: question, state: "claimed", seat: @seat)

    check_reset("job.finished") do
      submit_result(@seat, job, { "outcome" => "passed_on", "answer" => nil, "basis" => nil }, tokens: 0)
    end
  end

  test "a finished contract draft keeps the reset with the job in the log audit" do
    @seat = running_seat(role: "planner")
    restart
    task = scenario.task(state: "backlog")
    job = scenario.job(kind: "contract_draft", task: task, state: "claimed", seat: @seat)

    check_reset("job.finished") { submit_result(@seat, job, contract_body, tokens: 0) }
    assert_equal "ready", task.reload.state
  end

  test "a reported outward action completion resets the count" do
    restart
    task = scenario.finishing_task(builder: @seat, actions: [ { kind: "send", description: "Send the sample.", state: "started" } ])
    acknowledge(task)
    action = Action.find_by!(task_id: task.id)

    check_reset("action.reported_done") { seat_command(@seat, "report_action_done", { "id" => task.id, "aid" => action.id }) }
  end

  test "asking a blocking question and releasing the task do not reset the count" do
    restart
    @seat.update_columns(run_started_at: scenario.database_now - 600)
    task = building

    assert_completed(seat_command(@seat, "ask_question", { "id" => task.id, "text" => "Which sample?",
      "assumption" => "Use the first sample.", "blocking" => true }))
    assert_equal 1, @seat.reload.run_restart_attempts
    assert_completed(seat_command(@seat, "release", { "id" => task.id, "reason" => "unable_to_continue" }))
    assert_equal 1, @seat.reload.run_restart_attempts
    assert_empty reset_events
  end

  test "an automatic launch that never starts a process uses the same retry budget" do
    assert_completed(stop)
    3.times do
      force_due
      sweep
      assert_completed(helper_command("report_request_result",
        { "id" => starts.last.id, "result" => result_body(outcome: "failed", checks: []) }))
    end
    assert_equal "open", item.state
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
  end

  test "a replacement helper can pick up the same automatic start" do
    assert_completed(stop)
    assert_completed(owner_command("issue_helper_token", { "name" => "Replacement" }))
    assert_empty starts
    force_due
    sweep
    request = starts.sole
    request.update!(state: "picked_up", picked_up_at: scenario.database_now)
    assert_completed(helper_command("issue_seat_token", { "id" => request.id }))
    assert @seat.reload.token_hash

    assert_completed(owner_command("issue_helper_token", { "name" => "Replacement again" }))
    assert_nil @seat.reload.token_hash
    assert_equal "queued", request.reload.state
    assert_equal [ request.id ], starts.pluck(:id)
    assert_equal 1, restart_events.size
    started(request)
    assert_completed(stop)
    assert_in_delta 300, @seat.reload.run_restart_due_at - scenario.database_now, 2
  end

  test "a successful automatic start result can stand in for a lost start report" do
    assert_completed(stop)
    force_due
    sweep
    request = starts.sole
    assert_completed(helper_command("issue_seat_token", { "id" => request.id }))
    assert_completed(helper_command("report_request_result", { "id" => request.id, "result" => result_body }))

    assert_equal "running", @seat.reload.run_state
    assert_nil @seat.run_restart_request_id
    assert_completed(stop)
    assert_in_delta 300, @seat.reload.run_restart_due_at - scenario.database_now, 2
  end

  test "a credential hold closes with its own start even when it displaces a queued retry" do
    assert_completed(stop)
    force_due
    sweep
    retry_request = starts.sole
    task = scenario.task(state: "working", builder: @seat)
    credential = Credential.find(@seat.credential_id)
    scenario.limit_credential(credential, reset_at: scenario.database_now + 3600)
    hold = scenario.hold(task, reason: "credential_limit", item: false, credential: credential)
    assert_refused("invalid_state", helper_command("issue_seat_token", { "id" => retry_request.id }))
    replacement = scenario.credential

    sweep
    assert hold.reload.closed_at
    assert_equal "failed", retry_request.reload.state
    assert_equal [ replacement.id, task.id ], [ starts.last.credential_id, starts.last.params.fetch("task_id") ]
    assert_equal 1, restart_events.size
  end

  test "an error on the third retry opens the item even if the agent was since paused" do
    exhaust do |attempt|
      assert_completed(owner_command("pause_seat", { "id" => @seat.id })) if attempt == 2
    end
    assert_equal "open", item.state
  end

  test "owner Stop cancels an automatic start already in the queue" do
    assert_completed(stop)
    force_due
    sweep
    request = starts.sole
    assert_completed(owner_command("stop_seat", { "id" => @seat.id }))

    assert_equal "failed", request.reload.state
    assert_refused("invalid_state", helper_command("issue_seat_token", { "id" => request.id }))
    assert_nil @seat.reload.run_restart_due_at
  end

  test "audit checks that the queued request belongs to the agent and replay checks its attempt count" do
    assert_completed(stop)
    force_due
    sweep
    starts.sole.update_columns(seat_id: running_seat.id)
    @seat.update_columns(run_restart_attempts: 2)

    findings = Leverage::LogAudit.call(scenario.workspace_id, after_seq: @setup_seq)
    assert(findings.any? { |line| line.include?("seat.run_restart_queued has unexpected") }, findings.join("\n"))
    diff = Leverage::Replay.diff(scenario.workspace_id)
    assert(diff.any? { |line| line.include?("run_restart_attempts: the log says 1, the table says 2") }, diff.join("\n"))
  end

  test "audit flags a reset linked to evidence attachment instead of the completed work" do
    restart
    task = building
    before = scenario.workspace.reload.last_seq
    reset = Leverage::SeatRestarts.method(:reset)
    wrong_cause = lambda do |ctx, seat, **options|
      reset.call(ctx, seat, **options.merge(cause_id: ctx.events.last.id))
    end
    answering(Leverage::SeatRestarts, :reset, wrong_cause) { assert_completed(pass_criterion(task)) }

    findings = Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
    assert(findings.any? { |line| line.include?("seat.run_restart_reset has unexpected") }, findings.join("\n"))
  end

  test "replay detects a stale attempt count after completed work reset it" do
    restart
    task = building
    check_reset("criterion.passed") { pass_criterion(task) }
    @seat.update_columns(run_restart_attempts: 1)

    assert_includes Leverage::Replay.diff(scenario.workspace_id), "seats #{@seat.id}: the table has a row the log does not make"
  end

  private

  def stop(reason = "error")
    helper_command("report_run_stopped", { "id" => @seat.id, "credential_id" => @seat.credential_id,
      "observed_at" => scenario.database_now.iso8601, "stop_reason" => reason })
  end

  def started(request = nil, issue_token: true)
    if request && issue_token
      assert_completed(helper_command("issue_seat_token", { "id" => request.id }))
    end
    assert_completed(helper_command("report_run_started", { "id" => @seat.id, "credential_id" => @seat.credential_id,
      "observed_at" => scenario.database_now.iso8601, "tool_version" => "1.0.0" }))
    if request
      assert_completed(helper_command("report_request_result", { "id" => request.id, "result" => result_body }))
    end
  end

  def exhaust
    assert_completed(stop)
    3.times do |attempt|
      force_due
      sweep
      started(starts.last)
      yield attempt if block_given?
      assert_completed(stop)
    end
    assert_equal "open", item.state
  end

  def restart(report_started: true)
    assert_completed(stop)
    force_due
    sweep
    request = starts.last
    if report_started
      started(request)
    else
      assert_completed(helper_command("issue_seat_token", { "id" => request.id }))
    end
    assert_equal 1, @seat.reload.run_restart_attempts
    request
  end

  def building
    scenario.task(state: "working", builder: @seat).tap { |task| acknowledge(task) }
  end

  def acknowledge(task)
    assert_completed(seat_command(@seat, "acknowledge_briefing",
      { "id" => task.id, "briefing_hash" => Leverage::Briefing.hash_for(task, seat: @seat) }))
  end

  def pass_criterion(task)
    criterion = Criterion.find_by!(task_id: task.id, kind: "build")
    seat_command(@seat, "pass_criterion",
      { "id" => task.id, "cid" => criterion.id, "evidence" => { "kind" => "note", "value" => "The sample is complete." } })
  end

  def submit(task)
    seat_command(@seat, "submit", { "id" => task.id, "handoff_note" => "Sample complete.", "work_reference" => nil })
  end

  def check_reset(type)
    before = scenario.workspace.reload.last_seq
    written = events_written { assert_completed(yield) }
    work = written.find { |event| event.type == type }
    assert work, "expected #{type}"
    reset = reset_events.sole
    assert_equal [ work.id, work.command_id, @seat.id, @seat.id ], [ reset.cause_id, reset.command_id, reset.actor_id, reset.subject_id ]
    assert_equal 0, @seat.reload.run_restart_attempts
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: before)
  end

  def force_due = @seat.update_columns(run_restart_due_at: scenario.database_now - 1)
  def sweep = Leverage::Sweep.sweep_workspace(scenario.workspace_id)
  def restart_events = Event.where(workspace_id: scenario.workspace_id, type: "seat.run_restart_queued").order(:seq).to_a
  def reset_events = Event.where(workspace_id: scenario.workspace_id, type: "seat.run_restart_reset")
  def starts = HelperRequest.where(workspace_id: scenario.workspace_id, seat_id: @seat.id, kind: "start_seat").order(:requested_at)
  def items = InboxItem.where(workspace_id: scenario.workspace_id, kind: "agent_restart_failed", about_id: @seat.id)
  def item = items.where(state: "open").sole
end
