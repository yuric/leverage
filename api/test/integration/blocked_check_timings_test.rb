require "test_helper"
require_relative "../support/http_calls"

# Release acceptance (PRD, Rule checks): "A model-checked rule blocks a
# submit. The reason reaches the builder and the check's attempts show queue
# time and run time." The end-to-end run reads queue and run seconds on a
# check that passes; this reads them on the BLOCKING check, over HTTP, with a
# stand-in orchestrator's verdict: each attempt of the failed check carries
# when it was queued, started and finished, the check's queue and run seconds
# are those of its last attempt, and the builder's next reads carry the
# reason. A second test times the first attempt out before the retry fails.
class BlockedCheckTimingsTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  REASON = "The handoff note names no test.".freeze

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner_token
    @builder = @scenario.seat(role: "builder", credential: @scenario.credential(provider: "claude"))
    @orchestrator = @scenario.orchestrator(credential: @scenario.credential(provider: "codex"))
    @rule = @scenario.rule(name: "Every submit names the tests that ran", hook: "task.before_submit",
      instruction: "The handoff note names each test the builder ran and its result.", run_timeout_seconds: 60)
    @task = @scenario.task(state: "working", builder: @builder)
  end

  def builder_token = @scenario.token_for(@builder)

  def orchestrator_token = @scenario.token_for(@orchestrator)

  def work_done
    call("get_task_briefing", token: builder_token, ids: { "id" => @task.id })
    assert_response :ok
    call("acknowledge_task_briefing", token: builder_token, key: new_key("ack"), ids: { "id" => @task.id },
      body: { "briefing_hash" => response.parsed_body.dig("briefing", "hash") })
    assert_response :ok, response.body
    criterion = Criterion.where(task_id: @task.id, kind: "build").order(:position).first
    ids = { "id" => @task.id, "cid" => criterion.id }
    call("start_criterion", token: builder_token, key: new_key("start"), ids: ids)
    assert_response :ok, response.body
    call("pass_criterion", token: builder_token, key: new_key("pass"), ids: ids,
      body: { "evidence" => { "kind" => "link", "value" => "https://example.test/work/build" } })
    assert_response :ok, response.body
  end

  def submit
    key = new_key("submit")
    call("submit_task", token: builder_token, key: key, ids: { "id" => @task.id },
      body: { "handoff_note" => "Done; see the evidence.", "work_reference" => "branch task-1" })
    assert_response :accepted, response.body
    assert_equal "pending", response.parsed_body.fetch("outcome")
    key
  end

  def claim_job
    call("claim_next_job", token: orchestrator_token, key: new_key("job"))
    assert_response :ok, response.body
    response.parsed_body.dig("result", "job_id")
  end

  def fail_job(job_id)
    call("submit_job_result", token: orchestrator_token, key: new_key("verdict"), ids: { "id" => job_id },
      body: { "result" => { "result" => "failed", "reason" => REASON }, "tokens" => 300, "spend" => 0 })
    assert_response :ok, response.body
    assert_equal "completed", response.parsed_body.fetch("outcome")
  end

  def task_page_check
    call("get_task", token: @owner, ids: { "id" => @task.id })
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.fetch("rule_checks").sole
  end

  # The reason reaches the builder: its next read names the command by the
  # key it sent, and that returned key reads the refusal.
  def assert_builder_told(key)
    call("get_next", token: builder_token, query: { "wait" => 0 })
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ "command", key ], response.parsed_body.values_at("kind", "id")
    call("get_command", token: builder_token, ids: { "key" => response.parsed_body.fetch("id") })
    assert_response :ok
    assert_response_matches_contract
    assert_equal "refused", response.parsed_body.fetch("outcome"), response.body
    assert_equal [ @rule.id, REASON ], response.parsed_body.fetch("refusal").values_at("rule_id", "reason"),
      "the builder is told which rule and why"
    assert_equal "working", @task.reload.state, "a blocked submit leaves the task with its builder"
  end

  test "a failed model check of a submit shows each attempt's queue and run time, and its reason reaches the builder" do
    setup_seq = @scenario.workspace.reload.last_seq
    work_done
    key = submit
    sleep 0.05 # the check waits in the queue before the checker claims it
    job_id = claim_job
    sleep 0.05 # the checker runs
    fail_job(job_id)
    assert_builder_told(key)

    shown = task_page_check
    assert_equal [ @rule.id, "model", "block", "failed", REASON ],
      shown.values_at("rule_id", "checker", "on_fail", "result", "reason")
    attempts = shown.fetch("attempts")
    assert_equal [ 1 ], attempts.map { |attempt| attempt.fetch("attempt_number") }
    attempts.each do |attempt|
      queued, started, finished = %w[queued_at started_at finished_at].map { |name| attempt.fetch(name) }
      refute_nil queued, "queued"
      refute_nil started, "started"
      refute_nil finished, "finished"
      assert_operator Time.iso8601(started), :>, Time.iso8601(queued), "queue time"
      assert_operator Time.iso8601(finished), :>, Time.iso8601(started), "run time"
    end
    last = attempts.last
    assert_in_delta Time.iso8601(last.fetch("started_at")) - Time.iso8601(last.fetch("queued_at")),
      shown.fetch("queue_seconds"), 0.001
    assert_in_delta Time.iso8601(last.fetch("finished_at")) - Time.iso8601(last.fetch("started_at")),
      shown.fetch("run_seconds"), 0.001
    assert_operator shown.fetch("queue_seconds"), :>=, 0.05
    assert_operator shown.fetch("run_seconds"), :>=, 0.05

    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup_seq)
  end

  test "a run timeout then a failed retry: each attempt keeps its own times and the summary is the retry's" do
    work_done
    key = submit
    first_job = Job.find(claim_job)
    # The checker's first run began ten minutes ago, queued ten seconds
    # before that, and outlasts the rule's run timeout; the next command
    # times the job out and queues the check again as a new attempt.
    past = Time.current - 600
    first_job.update_columns(queued_at: past - 10, claimed_at: past)
    RuleCheckAttempt.where(job_id: first_job.id).update_all(queued_at: past - 10, started_at: past)
    second_id = claim_job
    refute_equal first_job.id, second_id, "the check is queued again as a new job"
    sleep 0.05
    fail_job(second_id)
    assert_builder_told(key)

    shown = task_page_check
    first, second = shown.fetch("attempts")
    assert_equal [ 1, 2 ], [ first, second ].map { |attempt| attempt.fetch("attempt_number") }
    spans = [ first, second ].map do |attempt|
      queued, started, finished = %w[queued_at started_at finished_at].map do |name|
        value = attempt.fetch(name)
        refute_nil value, "attempt #{attempt.fetch("attempt_number")} #{name}"
        Time.iso8601(value)
      end
      assert_operator queued, :<=, started, "attempt #{attempt.fetch("attempt_number")} starts after it was queued"
      assert_operator started, :<=, finished, "attempt #{attempt.fetch("attempt_number")} ends after it started"
      [ started - queued, finished - started ]
    end
    assert_equal "timed_out", first_job.reload.state
    assert_equal first_job.finished_at.utc.iso8601(6), Time.iso8601(first.fetch("finished_at")).utc.iso8601(6),
      "the timed out attempt ends when its job did"
    assert_in_delta 10, spans.first.first, 0.001, "the first attempt's own queue time"
    assert_operator spans.first.last, :>=, 60, "the first attempt ran past its timeout"
    assert_in_delta spans.last.first, shown.fetch("queue_seconds"), 0.001, "the summary is the retry's, not the first attempt's"
    assert_in_delta spans.last.last, shown.fetch("run_seconds"), 0.001
    assert_operator shown.fetch("run_seconds"), :<, 60
  end

  test "a check withdrawn before the checker claimed it keeps the end that was recorded" do
    work_done
    submit
    call("cancel_task", token: @owner, key: new_key("cancel"), ids: { "id" => @task.id })
    assert_response :ok, response.body

    attempt = task_page_check.fetch("attempts").sole
    assert_nil attempt.fetch("started_at"), "no checker ever started it"
    refute_nil attempt.fetch("finished_at"), "the withdrawal's recorded end is kept"
    assert_equal RuleCheckAttempt.find_by!(rule_check_id: RuleCheck.find_by!(task_id: @task.id).id).finished_at.utc.iso8601(6),
      Time.iso8601(attempt.fetch("finished_at")).utc.iso8601(6)
  end
end
