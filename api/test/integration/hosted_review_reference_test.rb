require "test_helper"
require_relative "../support/http_calls"
require_relative "../support/trace_runner"

class HostedReviewReferenceTest < ActionDispatch::IntegrationTest
  include HttpCalls
  include OpenapiAssertions

  test "review claim and refresh return the recorded snapshot instead of the work folder" do
    scenario, task = hosted_submission(commands: 7)
    snapshot = Review.find_by!(task_id: task.id).snapshot_path
    assert snapshot.present?
    refute_equal task.work_reference, snapshot

    assert_equal [ snapshot, snapshot ], review_references(scenario, task)
  end

  test "a reviewer cannot claim a hosted submission while its snapshot is pending" do
    scenario, task = hosted_submission(commands: 6)
    reviewer = Seat.find_by!(workspace_id: task.workspace_id, role: "reviewer")
    call("claim_next_review", token: scenario.token_for(reviewer), key: new_key)
    assert_response :conflict
    assert_equal "not_eligible", response.parsed_body.dig("refusal", "code")
  end

  test "review claim and refresh still return the work folder when a failed snapshot is waived" do
    scenario, task = hosted_submission(commands: 6)
    helper = Helper.find_by!(workspace_id: task.workspace_id)
    snapshot_request = HelperRequest.find_by!(workspace_id: task.workspace_id, kind: "snapshot_work")
    call("report_snapshot_failed", token: scenario.token_for(helper), key: new_key, ids: { "id" => task.id },
      body: { "helper_request_id" => snapshot_request.id, "cause" => "copy_failed" })
    assert_response :ok

    call("get_task", token: scenario.owner_token, ids: { "id" => task.id })
    assert_response :ok
    card = response.parsed_body.fetch("live_app")
    call("waive_action", token: scenario.owner_token, key: new_key, ids: { "id" => card.fetch("action_id") },
      body: { "live_app_revision" => card.fetch("revision") })
    assert_response :ok

    assert_equal [ task.work_reference, task.work_reference ], review_references(scenario, task)
  end

  test "ordinary review claim and refresh still return the work folder" do
    scenario = Scenario.new
    scenario.seat(role: "reviewer")
    task = scenario.task(state: "in_review")

    assert_equal [ task.work_reference, task.work_reference ], review_references(scenario, task)
  end

  private

  def hosted_submission(commands:)
    runner = TraceRunner.new("29-hosted-app-deploy").run(commands)
    assert_empty runner.failures
    [ runner.scenario, Task.find_by!(workspace_id: runner.workspace_id) ]
  end

  def review_references(scenario, task)
    reviewer = Seat.find_by!(workspace_id: task.workspace_id, role: "reviewer")
    token = scenario.token_for(reviewer)
    call("claim_next_review", token: token, key: new_key)
    assert_response :ok
    assert_response_matches_contract
    claim = response.parsed_body.fetch("result")
    assert_equal task.id, claim.fetch("review").fetch("task_id")

    call("get_review_briefing", token: token, ids: { "id" => claim.fetch("review").fetch("id") })
    assert_response :ok
    assert_response_matches_contract
    bound = Review.find_by!(task_id: task.id).snapshot_hash
    [ claim, response.parsed_body ].each do |reply|
      assert_equal bound, reply.fetch("briefing").fetch("review_snapshot_hash") if bound
      assert_not reply.fetch("briefing").key?("review_snapshot_hash") unless bound
    end
    if claim.fetch("work_reference") != task.work_reference
      [ claim, response.parsed_body ].each do |reply|
        refute_includes reply.fetch("briefing").to_json, task.work_reference
      end
    end
    [ claim.fetch("work_reference"), response.parsed_body.fetch("work_reference") ]
  end
end
