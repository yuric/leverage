require "test_helper"

class JobsAnyKindTest < ActiveSupport::TestCase
  include OpenapiAssertions

  setup do
    @scenario = Scenario.new
    @task = @scenario.task(state: "backlog")
  end

  test "a role is offered each kind it can claim, oldest first, and keeps the job it holds" do
    definitions = Leverage::Contract.jobs.fetch("jobs")
    definitions.group_by { |job| job.fetch("claimer_role") }.each do |role, kinds|
      seat = @scenario.seat(role: role)
      base = @scenario.database_now
      jobs = kinds.map.with_index do |definition, index|
        kind = definition.fetch("kind")
        task, target, input = @task, @task, {}
        if kind == "propose_solutions"
          capability = definition.fetch("capability")
          SeatCapability.create!(workspace_id: @task.workspace_id, seat_id: seat.id, capability: capability)
          @scenario.append("seat.capabilities_declared", subject: seat, actor_kind: "seat", actor_id: seat.id,
            payload: { capabilities: [ capability ] })
          next solution_job_fixture(at: base + index.seconds)
        end
        Leverage::Jobs.queue(@scenario.context(at: base + index.seconds),
          kind: kind, task: task, target: target, seat_role: role, input: input)
      end
      # Use the last queue time, so all jobs are in the running for the offer.
      ctx = @scenario.context(at: jobs.last.queued_at)
      jobs.each do |job|
        assert_equal job, Leverage::Jobs.next_for(seat, at: ctx.at), job.kind
        assert_equal job.queued_at + ctx.workspace.check_queue_timeout_seconds, Leverage::Timers.job_due_at(job, :queue)
        assert_nil Leverage::Timers.job_due_at(job, :run)

        Leverage::Jobs.claim(ctx, job, seat)
        assert_equal job, Leverage::Jobs.next_for(seat, at: ctx.at)
        assert_equal job.claimed_at + ctx.workspace.check_run_timeout_seconds, Leverage::Timers.job_due_at(job, :run)
        Leverage::Jobs.finish(ctx, job, result: {}, tokens: 0, spend: 0)
      end
      assert_nil Leverage::Jobs.next_for(seat, at: ctx.at)
    end
  end

  %w[symbol string].each do |keys|
    test "queue and requeue keep the recommendation item revision from a #{keys}-key input" do
      original = solution_job_fixture
      item = InboxItem.find(original.target_id)
      task = Task.find(original.task_id)
      opened = Event.find_by!(type: "inbox.opened", subject_id: item.id)
      Leverage::InboxItems.revise(@scenario.context, item, cause: opened, task: task)
      assert_equal "withdrawn", original.reload.state
      input = original.input.deep_symbolize_keys.merge(revision: item.revision)
      input = input.deep_stringify_keys if keys == "string"

      job = Leverage::Jobs.queue(@scenario.context, kind: "propose_solutions", task: task,
        target: item, seat_role: "orchestrator", input: input)

      assert_equal [ "inbox_item", item.id, 2 ], job.reload.values_at(:target_kind, :target_id, :item_revision)
      assert_equal 2, job.input.fetch("revision")
      assert_matches_component("ProposeSolutionsJobInput", job.input)
      due = Leverage::Timers.job_due_at(job, :queue)
      timed_out = @scenario.context(at: due)
      Leverage::Jobs.time_out(timed_out, job, :queue)
      retry_job = Leverage::Jobs.requeue(timed_out, job)

      assert_equal "timed_out", job.reload.state
      assert_equal [ "inbox_item", item.id, 2, "queued", 2, due, job.input ],
        retry_job.reload.values_at(:target_kind, :target_id, :item_revision, :state, :attempt_number, :queued_at, :input)
      assert_equal %w[job.queued job.timed_out job.requeued], Event.where(subject_id: job.id).order(:seq).pluck(:type)
      refute Event.exists?(type: "job.queued", subject_id: retry_job.id)
    end
  end

  test "an approval attempt uses its rule version's timeouts and the two check timers" do
    action = Action.create!(workspace_id: @task.workspace_id, task_id: @task.id, position: 1, kind: "send", state: "requested")
    rule = @scenario.rule(hook: "action.requested", queue_timeout_seconds: 71, run_timeout_seconds: 109)
    check = @scenario.rule_check(@task, rule: rule, subject: action, attempts: 0)
    seat = @scenario.orchestrator
    request = Leverage::Transitions::Request.new(command: "request_action", workspace_id: @task.workspace_id,
      caller_kind: nil, caller_id: nil, key: nil, request_hash: nil, params: { "action_id" => action.id })
    ctx = @scenario.context(request: request)
    attempt = Leverage::RuleChecks.queue_attempt(ctx, check, kind: "approval")
    job = Job.find(attempt.job_id)
    queue_due = attempt.queued_at + 71

    assert_equal "check_queue_timeout", Leverage::Timers.job_timer_for(job)
    assert_equal queue_due, Leverage::Timers.job_due_at(job, :queue)
    assert_empty Leverage::Timers.due_jobs(@task.workspace_id, queue_due - 1.second, "check_queue_timeout", limit: 1)
    assert_equal [ job ], Leverage::Timers.due_jobs(@task.workspace_id, queue_due, "check_queue_timeout", limit: 1)

    Leverage::Jobs.claim(ctx, job, seat)
    Leverage::RuleChecks.start(ctx, check, job: job, seat: seat)
    run_due = attempt.reload.started_at + 109

    assert_equal "check_run_timeout", Leverage::Timers.job_timer_for(job)
    assert_equal run_due, Leverage::Timers.job_due_at(job, :run)
    assert_equal [ job ], Leverage::Timers.due_jobs(@task.workspace_id, run_due, "check_run_timeout", limit: 1)

    # Advance the stored start time to put the run past its deadline.
    attempt.update!(started_at: ctx.at - 110.seconds)
    timeout = Leverage::Sweep.timer(@task.workspace_id, "check_run_timeout", "job_id" => job.id)

    assert_equal [ job.id ], timeout.result.fetch("timed_out_job_ids")
    retry_attempt = RuleCheckAttempt.find_by!(rule_check_id: check.id, attempt_number: attempt.attempt_number + 1)
    retry_job = Job.find(retry_attempt.job_id)
    assert_equal [ "approval", "queued" ], [ retry_job.kind, retry_job.state ]
    assert Leverage::Timers.second_miss?(retry_job)
  end

  test "a second approval miss reaches the owner while the General seat builds" do
    general = @scenario.seat(role: "general", last_polled_at: @scenario.database_now)
    @scenario.task(state: "working", builder: general)
    task = @scenario.finishing_task(actions: [ { state: "requested" } ])
    action = Action.find_by!(task_id: task.id, state: "requested")
    rule = @scenario.rule(hook: "action.requested", queue_timeout_seconds: 71)
    check = @scenario.rule_check(task, rule: rule, subject: action, attempts: 0)
    request = Leverage::Transitions::Request.new(command: "request_action", workspace_id: task.workspace_id,
      caller_kind: nil, caller_id: nil, key: nil, request_hash: nil, params: { "action_id" => action.id })
    attempt = Leverage::RuleChecks.queue_attempt(@scenario.context(request: request), check, kind: "approval")

    2.times do
      ago = @scenario.database_now - 72
      attempt.update_columns(queued_at: ago)
      Job.where(id: attempt.job_id).update_all(queued_at: ago)
      outcome = Leverage::Sweep.timer(task.workspace_id, "check_queue_timeout", "job_id" => attempt.job_id)
      assert outcome.completed?
      attempt = RuleCheckAttempt.where(rule_check_id: check.id).order(:attempt_number).last
    end

    assert_equal "error", check.reload.result
    assert Hold.exists?(task_id: task.id, rule_check_id: check.id, reason: "owner_approval", closed_at: nil)
    refute Job.exists?(target_id: check.id, state: "queued")
  end

  private

  def solution_job_fixture(at: nil)
    task = @scenario.task(state: "working")
    task.update!(budget_cap: 2)
    hold = Leverage::Holds.open(@scenario.context(at: at), task: task, reason: "budget")
    item = InboxItem.find_by!(workspace_id: task.workspace_id, hold_id: hold.id, state: "open")
    job = Job.find_by!(kind: "propose_solutions", task_id: task.id, target_id: item.id)
    assert_equal %w[raise_cap cancel other], item.choices
    assert_equal item.choices - [ "other" ], job.input.dig("material", "choices").pluck("choice")
    assert_matches_component("ProposeSolutionsJobInput", job.input)
    job
  end
end
