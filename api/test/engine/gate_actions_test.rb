require "test_helper"

class GateActionsTest < ActiveSupport::TestCase
  G = Leverage::Gating
  Gate = Leverage::Transitions::Gate

  setup do
    @scenario = Scenario.new
    @task = @scenario.finishing_task(holder: false, actions: [ { kind: "send", description: "Sample notice" } ])
    @action = Action.find_by!(task_id: @task.id)
    @policy = setup_rule("policy", "model")
  end

  test "a blocking failed gate stops the action without planning an approval" do
    failed = setup_rule("gate", "app", app_result: "failed")
    G.implementation = G::StandIn.new(rules: [ failed, @policy ])
    ctx = @scenario.context

    Gate.request_action(ctx, @action)

    assert_equal "stopped", @action.reload.state
    assert_empty Job.where(task_id: @task.id, kind: "approval")
    hold = Hold.find_by!(task_id: @task.id, reason: "action_stopped")
    assert_equal failed.fetch(:id), hold.rule_id
    item = InboxItem.find_by!(hold_id: hold.id)
    assert_includes item.choices, "override_once"
  end

  test "a running blocking gate defers the approval until check re-entry" do
    gate = setup_rule("gate", "model")
    G.implementation = G::StandIn.new(rules: [ gate, @policy ])
    ctx = @scenario.context
    Gate.request_action(ctx, @action)
    assert_equal [ "rule_check" ], Job.where(task_id: @task.id).pluck(:kind)
    assert_empty Leverage::Holds.open_holds(@task)

    check = ::RuleCheck.find_by!(task_id: @task.id, rule_id: gate.fetch(:id))
    input = { "contract_version" => @task.contract_version, "action_kind" => @action.kind, "action_description" => @action.description }
    request = G::Request.new(workspace_id: @task.workspace_id, task_id: @task.id, project_id: @task.project_id,
      hook: "action.requested", round: @task.round, subject_kind: "action", subject_id: @action.id,
      requester_kind: "app", requester_id: nil, command_key: nil, inputs: input)
    G.implementation = G::StandIn.new(rules: [ gate, @policy ], actions: {
      @action.id => { request: request, checks: [ { id: check.id, rule_id: gate.fetch(:id), result: "passed" } ] }
    })
    trigger = G::Trigger.new(kind: :check_finished, rule_check_id: check.id)
    Leverage::CheckReentry.after(ctx, check, trigger)
    Leverage::CheckReentry.after(ctx, check, trigger)

    assert_equal 1, Job.where(task_id: @task.id, kind: "approval").count
  end

  test "only the check that stopped the action can override its stop" do
    failed = setup_rule("gate", "app", app_result: "failed")
    G.implementation = G::StandIn.new(rules: [ failed, @policy ])
    Gate.request_action(@scenario.context, @action)
    check = ::RuleCheck.find_by!(task_id: @task.id, rule_id: failed.fetch(:id))
    other = @scenario.rule_check(@task, rule: @scenario.rule(hook: "action.requested"), subject: @action, result: "failed")
    assert_equal :refused, override(other).outcome

    assert_equal :completed, override(check).outcome
    assert_equal "approved", @action.reload.state
    assert_empty Leverage::Holds.open_holds(@task)
    assert_empty Job.where(task_id: @task.id, kind: "approval")
  end

  # FR-176: only the owner approves Deploy a live app, for the digest shown.
  # Letting the failed gate through clears that gate's stop and asks for
  # the owner's approval of the image; it does not approve the deploy.
  test "overriding the failed gate that stopped a deploy asks for the owner's approval of its image" do
    task = @scenario.finishing_task(holder: false, actions: [ { kind: "deploy", description: "Deploy a live app" } ])
    deploy = Action.find_by!(task_id: task.id)
    digest = "9" * 64
    deploy.update!(image_digest: digest)
    failed = setup_rule("gate", "app", app_result: "failed")
    G.implementation = G::StandIn.new(rules: [ failed ])
    Gate.request_action(@scenario.context, deploy)
    assert_equal "stopped", deploy.reload.state
    check = ::RuleCheck.find_by!(task_id: task.id, rule_id: failed.fetch(:id))

    # The override requests the deploy again and the gates in force run.
    # The stand-in keeps no stored results, so it is given none in force
    # here; DeployOverrideGatesTest runs the rules engine on the overridden
    # gate and on one enabled while the deploy was stopped.
    G.implementation = G::StandIn.new(rules: [])
    assert_equal :completed, override(check).outcome
    assert_equal "requested", deploy.reload.state
    assert_nil Hold.find_by(task_id: task.id, reason: "action_stopped", closed_at: nil)
    hold = Hold.find_by!(task_id: task.id, reason: "owner_approval", closed_at: nil)
    assert_equal deploy.id, hold.action_id
    assert_empty Job.where(task_id: task.id, kind: "approval"), "the orchestrator never approves a deploy"
    item = InboxItem.find_by!(hold_id: hold.id)
    approve = owner_request("approve_action", { "id" => deploy.id, "live_app_revision" => Leverage::HostedApps.card_revision(deploy) })
    assert_equal [ "invalid_state", Leverage::HostedApps::APPROVE_UNBOUND ], [ approve.refusal&.code, approve.refusal&.reason ],
      "an approval that names its card and no digest is refused"
    binding = { "item_id" => item.id, "revision" => item.revision, "choice" => "approve", "shown_values" => { "image_digest" => digest } }
    assert_equal :completed, owner_request("approve_action", { "id" => deploy.id, "binding" => binding }).outcome
    assert_equal "approved", deploy.reload.state
  end

  private

  def owner_request(command, params)
    Leverage::Transitions.apply(Leverage::Transitions::Request.new(command: command, workspace_id: @task.workspace_id,
      caller_kind: "owner", caller_id: @scenario.owner.id, key: SecureRandom.uuid,
      request_hash: Digest::SHA256.hexdigest(params.to_json), params: params))
  end

  def override(check)
    params = { "id" => check.id, "reason" => "Sample override reason" }
    Leverage::Transitions.apply(Leverage::Transitions::Request.new(command: "override_check", workspace_id: @task.workspace_id,
      caller_kind: "owner", caller_id: @scenario.owner.id, key: SecureRandom.uuid,
      request_hash: Digest::SHA256.hexdigest(params.to_json), params: params))
  end

  def setup_rule(kind, checker, **options)
    rule = @scenario.rule(hook: "action.requested", kind: kind, checker: checker)
    { id: rule.id, version_id: @scenario.current_version(rule).id, hook: "action.requested", kind: kind, checker: checker,
      on_fail: "block", route: "owner", enabled: true, **options }
  end
end
