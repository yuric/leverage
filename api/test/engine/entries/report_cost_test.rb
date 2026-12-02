require "test_helper"
require_relative "jobs_support"

class ReportCostTest < ActiveSupport::TestCase
  include JobsSupport

  setup do
    use_scenario
    @builder = own_seat
    @task = scenario.task(state: "working", builder: @builder)
    @params = { "id" => @task.id, "tokens" => 0, "spend" => 0 }
  end

  test "a General agent taking the task after a recommendation is withdrawn cannot charge its cap" do
    project = scenario.project
    task = scenario.task(state: "ready", project: project)
    task.update!(budget_cap: 1)
    agent = own_seat(role: "general")
    hold = scenario.hold(task, reason: "budget")
    item = InboxItem.find_by!(hold_id: hold.id)
    job = Job.find_by!(target_id: item.id, kind: "propose_solutions")
    assert_completed(seat_command(agent, "declare_capabilities", { "capabilities" => [ "propose_solutions" ] }))
    assert_completed(claim_job(agent))
    params = { "id" => task.id, "job_id" => job.id, "tokens" => 4, "spend" => 2 }
    report_key = new_key
    written = events_written { assert_completed(seat_command(agent, "report_cost", params, key: report_key)) }
    assert_equal [ [ "cost.reported", job.id ] ], written.map { |event| event.values_at(:type, :subject_id) }
    assert_empty events_written { assert_completed(seat_command(agent, "report_cost", params, key: report_key)) }
    assert_equal [ 0, 2 ], [ task.reload.spent, project.reload.spent ]

    assert_completed(owner_command("change_task_cap", { "id" => task.id, "budget_cap" => 3 }))
    assert_equal "withdrawn", job.reload.state
    assert_completed(seat_command(agent, "claim", {}))
    assert_equal agent.id, task.reload.holder_seat_id
    assert_empty events_written { assert_refused("invalid_state", seat_command(agent, "report_cost", params)) }
    assert_equal [ 0, 2 ], [ task.reload.spent, project.reload.spent ]
  end

  test "an explicit job report requires the live job on the named task and its exact agent" do
    agent = own_seat(role: "general")
    hold = scenario.hold(@task, reason: "budget")
    job = Job.find_by!(kind: "propose_solutions", target_id: InboxItem.find_by!(hold_id: hold.id).id)
    assert_completed(seat_command(agent, "declare_capabilities", { "capabilities" => [ "propose_solutions" ] }))
    assert_completed(claim_job(agent))
    params = @params.merge("job_id" => job.id, "spend" => 1)
    assert_empty events_written { assert_refused("invalid_state", seat_command(@builder, "report_cost", params)) }
    other = scenario.task(state: "working", builder: agent)
    assert_raises(Leverage::Transitions::NotFound) { seat_command(agent, "report_cost", params.merge("id" => other.id)) }
    job.update!(claimed_at: scenario.database_now - 2.days)
    assert_refused("invalid_state", seat_command(agent, "report_cost", params))
    assert_empty Event.where(workspace_id: scenario.workspace_id, type: "cost.reported")
    assert_equal [ 0, 0 ], [ @task.reload.spent, other.reload.spent ]
  end

  test "a different builder cannot report cost on the holder's task" do
    other = own_seat
    events = events_written { assert_refused("not_holder", seat_command(other, "report_cost", @params)) }

    assert_empty events
  end

  test "a seat outside the task's workspace cannot report its cost" do
    params = @params.merge("id" => Scenario.new.task.id)

    assert_raises(Leverage::Transitions::NotFound) { seat_command(@builder, "report_cost", params) }
  end
end
