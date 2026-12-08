require "test_helper"
require_relative "entries/jobs_support"

# FR-212, ADR 0043 (proposed): "Let it through once" on the gate that
# stopped an action an agent added clears that gate and requests the action
# again, as for Deploy a live app (FR-176). Only the owner's own Approval
# item approves it, and no recommendation names that override.
class AgentActionsOverrideTest < ActiveSupport::TestCase
  include JobsSupport

  REASON = "Made-up override reason.".freeze

  setup do
    use_scenario
    @agent = scenario.seat(role: "general", may_add_actions: true)
    scenario.rule(key: "orchestrator_approves_actions", origin: "shipped")
    @gate = scenario.rule(hook: "action.requested", kind: "gate", checker: "app", checker_function: "minimum_criteria_count",
      parameters: { "minimum_count" => 99 }, route: "owner")
    @task = scenario.finishing_task(holder: false,
      actions: [ { kind: "publish", description: "Publish the made-up page", added_by_seat_id: @agent.id } ])
    @action = Action.find_by!(task_id: @task.id)
    Leverage::Transitions::Gate.request_action(scenario.context, @action)
    assert_equal "stopped", @action.reload.state
    @check = RuleCheck.where(task_id: @task.id, rule_id: @gate.id).sole
    @item = InboxItem.find_by!(kind: "stopped_action", about_id: @task.id, state: "open")
    @from = Event.where(workspace_id: scenario.workspace_id).maximum(:seq)
  end

  def recommended_contract(actions)
    { "recommended_choice" => "edit_contract", "reason" => REASON,
      "suggested_value" => { "contract" => contract_body.merge("actions" => actions) } }
  end

  def owner_approval = Hold.find_by(task_id: @task.id, reason: "owner_approval", closed_at: nil)

  test "overriding the gate that stopped an agent's action opens the owner's Approval item instead of approving it" do
    assert_completed owner_command("override_check", { "id" => @check.id, "reason" => REASON })

    assert_equal "requested", @action.reload.state
    refute Event.exists?(workspace_id: scenario.workspace_id, subject_id: @action.id, type: "action.approved")
    hold = owner_approval
    assert hold, "the owner's approval holds the task"
    assert InboxItem.exists?(hold_id: hold.id, kind: "approval", state: "open")
    assert_empty Job.where(task_id: @task.id, kind: %w[approval]), "no approval policy runs for it"
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @from), "log audit"
    assert_empty Leverage::Replay.diff(scenario.workspace_id), "replay"

    assert_completed owner_command("approve_action", { "id" => @action.id })
    assert_equal "approved", @action.reload.state
  end

  test "the same override of an action the owner wrote still approves it, as before" do
    @action.update_columns(added_by_seat_id: nil)
    assert_completed owner_command("override_check", { "id" => @check.id, "reason" => REASON })
    assert_equal "approved", @action.reload.state
    assert_nil owner_approval
  end

  test "no recommendation names the override of an agent's stopped action" do
    seat = own_seat(role: "general")
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "propose_solutions" ] })
    claim = claim_job(seat)
    assert_completed claim
    job = Job.find_by!(kind: "propose_solutions", target_id: @item.id, state: "claimed")
    choices = claim.result.dig("input", "material", "choices").pluck("choice")
    refute_includes choices, "override_once", "the job is not offered it"
    assert_includes choices, "waive"
    assert_includes Leverage::InboxSolutions.options(@item).pluck(:choice), "override_once", "the owner still is"

    override = { "recommended_choice" => "override_once", "reason" => REASON, "suggested_value" => { "reason" => REASON } }
    assert_refused("invalid_state", submit_result(seat, job, override))
    assert_nil @item.reload.recommended_choice
    waive = { "recommended_choice" => "waive", "reason" => REASON, "suggested_value" => {} }
    assert_completed submit_result(seat, job, waive)
    assert_equal "waive", @item.reload.recommended_choice

    @item.update_columns(recommended_choice: "override_once")
    options = Leverage::InboxSolutions.options(@item)
    assert options.none? { |option| option.fetch(:recommended) }, "a recorded override recommendation is not shown"
  end

  test "a recommended contract keeps an agent's action as it is: never removed, re-created, re-described or re-conditioned" do
    saved = ENV.fetch(Leverage::AgentActions::SWITCH, nil)
    ENV[Leverage::AgentActions::SWITCH] = "true"
    task = scenario.task(state: "working", builder: own_seat, actions: [
      { kind: "publish", description: "Publish the made-up page", added_by_seat_id: @agent.id, condition: "CI is green" },
      { kind: "send", description: "Send the made-up note" }
    ])
    marked = Leverage::Actions.for_task(task).first
    item = InboxItem.find_by!(hold_id: scenario.hold(task, reason: "rounds_exceeded", facts: { round: 3 }).id)
    seat = own_seat(role: "general")
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "propose_solutions" ] })
    # The hold queued the item's one live recommendation job; the seat takes it.
    job = Job.find_by!(kind: "propose_solutions", target_id: item.id, state: "queued")
    scenario.send(:claim_job, job, task, seat)
    note = { "kind" => "send", "description" => "Send the made-up note" }
    page = { "kind" => "publish", "description" => "Publish the made-up page", "condition" => "CI is green" }
    [ [ note ],
      [ page.merge("description" => "Publish another page"), note ],
      [ page.merge("id" => marked.id, "description" => "Publish another page"), note ],
      [ page.merge("description" => "Publish the made-up page."), note ],
      [ page.merge("id" => marked.id, "kind" => "send"), note ],
      [ note, page.merge("kind" => "send") ],
      [ page.merge("condition" => "CI and the review are green"), note ],
      [ page.merge("id" => marked.id, "condition" => "CI and the review are green"), note ],
      [ page.except("condition"), note ],
      # A copy of the agent's action beside it would be the owner's, open to policy.
      [ page, page, note ],
      [ page, note, page.except("condition") ],
      [ page.merge("id" => marked.id), note, page.merge("condition" => "Later") ] ].each do |actions|
      assert_refused("invalid_state", submit_result(seat, job, recommended_contract(actions)))
    end
    assert_nil item.reload.recommended_choice
    assert_completed submit_result(seat, job, recommended_contract([ page.merge("condition" => " CI is green "), note ]))
    assert_equal "edit_contract", item.reload.recommended_choice
  ensure
    ENV[Leverage::AgentActions::SWITCH] = saved
  end
end
