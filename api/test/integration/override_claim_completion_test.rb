require "test_helper"
require_relative "../support/http_calls"

# Release acceptance (PRD L910): "An override on a failed check is recorded
# with who, when and why, and lets the task proceed: for a refused submit,
# claim or move to Ready, on the seat's next request." Trace 17 and the
# rule-check tests prove the submit and the move to Ready through to
# completion; this proves the claim: over HTTP, a claim a failed
# task.before_claim check refused, the owner's override, and the same seat's
# next claim holding the task.
class OverrideClaimCompletionTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  REASON = "The builder knows the payments code; the model check was wrong.".freeze

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner_token
    @builder = @scenario.seat(role: "builder", credential: @scenario.credential(provider: "claude"))
    @orchestrator = @scenario.orchestrator(credential: @scenario.credential(provider: "codex"))
    @rule = @scenario.rule(name: "Only an agent that knows the payments code starts it", hook: "task.before_claim",
      instruction: "The agent's earlier work shows it has changed the payments code before.")
    @task = @scenario.task(state: "ready")
  end

  test "L910: a claim a failed check refused is let through by the owner's override and completes on the seat's next request" do
    setup_seq = @scenario.workspace.reload.last_seq

    # The builder's claim waits on the model check; the checker fails it.
    key = new_key("claim")
    call("claim_next_task", token: @scenario.token_for(@builder), key: key)
    assert_response :accepted, response.body
    assert_equal "pending", response.parsed_body.fetch("outcome")
    call("claim_next_job", token: @scenario.token_for(@orchestrator), key: new_key("job"))
    assert_response :ok, response.body
    job_id = response.parsed_body.dig("result", "job_id")
    call("submit_job_result", token: @scenario.token_for(@orchestrator), key: new_key("verdict"), ids: { "id" => job_id },
      body: { "result" => { "result" => "failed", "reason" => "No earlier payments work." }, "tokens" => 300, "spend" => 0 })
    assert_response :ok, response.body

    # The claim is refused, and the task is not held.
    assert_equal "ready", @task.reload.state
    assert_nil @task.builder_seat_id

    # The builder reads its refusal by the key its next read names; once read,
    # nothing more is offered.
    call("get_next", token: @scenario.token_for(@builder), query: { "wait" => 0 })
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ "command", key ], response.parsed_body.values_at("kind", "id")
    call("get_command", token: @scenario.token_for(@builder), ids: { "key" => response.parsed_body.fetch("id") })
    assert_response :ok
    assert_equal "refused", response.parsed_body.fetch("outcome"), response.body
    call("get_next", token: @scenario.token_for(@builder), query: { "wait" => 0 })
    assert_response :ok
    refute_equal "command", response.parsed_body.fetch("kind"), "the read refusal is not offered again"

    # The owner overrides with a reason: who, when and why are on the row.
    check = RuleCheck.find_by!(task_id: @task.id, hook: "task.before_claim")
    assert_equal "failed", check.result
    before = Time.current - 5
    call("override_check", token: @owner, key: new_key("override"), ids: { "id" => check.id }, body: { "reason" => REASON })
    assert_response :ok, response.body
    assert_equal "completed", response.parsed_body.fetch("outcome")
    call("get_task", token: @owner, ids: { "id" => @task.id })
    assert_response :ok
    assert_response_matches_contract
    shown = response.parsed_body.fetch("rule_checks").find { |item| item.fetch("id") == check.id }
    assert_equal [ @scenario.owner.id, REASON ], shown.values_at("overridden_by_user_id", "override_reason"), "who and why"
    assert_operator Time.iso8601(shown.fetch("overridden_at")), :>=, before, "when"
    event = Event.where(workspace_id: @scenario.workspace_id, type: "check.overridden", subject_id: check.id).sole
    assert_equal [ "owner", @scenario.owner.id ], [ event.actor_kind, event.actor_id ], "the log names who"

    # The override raises the refusal again for the builder, by the same key.
    call("get_next", token: @scenario.token_for(@builder), query: { "wait" => 0 })
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ "command", key ], response.parsed_body.values_at("kind", "id")
    call("get_command", token: @scenario.token_for(@builder), ids: { "key" => response.parsed_body.fetch("id") })
    assert_response :ok
    assert_response_matches_contract
    assert_equal "refused", response.parsed_body.fetch("outcome"), response.body

    # On the seat's next request the claim completes and the seat holds it.
    call("claim_next_task", token: @scenario.token_for(@builder), key: new_key("claim-again"))
    assert_response :ok, response.body
    assert_response_matches_contract
    assert_equal "completed", response.parsed_body.fetch("outcome"), response.body
    assert_equal "working", @task.reload.state
    assert_equal @builder.id, @task.builder_seat_id
    assert_equal [ check.id ], RuleCheck.where(task_id: @task.id, hook: "task.before_claim").pluck(:id),
      "the override stands in place of a new check"
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: setup_seq)
  end
end
