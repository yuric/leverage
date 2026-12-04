require "test_helper"

# "Let it through once" on the gate that stopped Deploy a live app (FR-176,
# L383): the override clears that gate and requests the deploy again, and
# the gates in force at that new request run before the owner's approval
# opens. A blocking gate the owner enabled while the deploy was stopped
# stops it again; the log audit and the replay accept every sequence.
class DeployOverrideGatesTest < ActiveSupport::TestCase
  Gate = Leverage::Transitions::Gate

  setup do
    @scenario = Scenario.new
    @first = app_gate(99)
    @task = @scenario.finishing_task(holder: false, actions: [ { kind: "deploy", description: "Deploy a live app" } ])
    @deploy = Action.find_by!(task_id: @task.id)
    @digest = @deploy.image_digest
    assert @digest.present?, "the scenario records the image the owner is shown"
    Gate.request_action(@scenario.context, @deploy)
    assert_equal "stopped", @deploy.reload.state
    @from = Event.where(workspace_id: @scenario.workspace_id).maximum(:seq)
  end

  # An app gate at action.requested that passes when the task has at least
  # minimum build criteria: 99 fails, 1 passes.
  def app_gate(minimum)
    @scenario.rule(hook: "action.requested", kind: "gate", checker: "app", checker_function: "minimum_criteria_count",
      parameters: { "minimum_count" => minimum }, route: "owner")
  end

  def owner(command, params)
    Leverage::Transitions.apply(Leverage::Transitions::Request.new(command: command, workspace_id: @scenario.workspace_id,
      caller_kind: "owner", caller_id: @scenario.owner.id, key: SecureRandom.uuid,
      request_hash: Digest::SHA256.hexdigest(params.to_json), params: params))
  end

  def check_of(rule) = RuleCheck.where(task_id: @task.id, rule_id: rule.id).order(:created_at).last

  def override(rule) = owner("override_check", { "id" => check_of(rule).id, "reason" => "Sample override reason" })

  def approval_hold = Hold.find_by(task_id: @task.id, reason: "owner_approval", closed_at: nil)

  def approve
    item = InboxItem.find_by!(hold_id: approval_hold.id)
    binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "approve",
                "shown_values" => { "image_digest" => @digest } }
    owner("approve_action", { "id" => @deploy.id, "binding" => binding })
  end

  def assert_log_accepted
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id, after_seq: @from), "log audit"
    assert_empty Leverage::Replay.diff(@scenario.workspace_id), "replay"
  end

  test "a blocking gate enabled while the deploy was stopped stops it again instead of opening approval" do
    second = app_gate(99)
    assert_equal :completed, override(@first).outcome
    assert_equal "stopped", @deploy.reload.state, "the gate in force now stops the deploy again"
    assert_nil approval_hold
    stopped = Hold.find_by!(task_id: @task.id, reason: "action_stopped", closed_at: nil)
    assert_equal second.id, stopped.rule_id
    assert_log_accepted

    assert_equal :completed, override(second).outcome
    assert_equal "requested", @deploy.reload.state
    assert approval_hold, "both gates let through: the owner's approval of the image"
    assert_empty Job.where(task_id: @task.id, kind: "approval"), "the orchestrator never approves a deploy"
    assert_equal :completed, approve.outcome
    assert_equal "approved", @deploy.reload.state
    assert_log_accepted
  end

  test "a passing gate enabled while the deploy was stopped runs, and the approval it leads to passes the log audit" do
    second = app_gate(1)
    assert_equal :completed, override(@first).outcome
    assert_equal "passed", check_of(second).result, "the gate in force now ran at the new request"
    assert approval_hold
    assert_equal :completed, approve.outcome
    assert_equal "approved", @deploy.reload.state
    assert_log_accepted
  end
end
