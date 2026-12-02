require "test_helper"
require_relative "../support/http_calls"

class TaskTagCallsTest < ActionDispatch::IntegrationTest
  include HttpCalls
  include OpenapiAssertions

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner_token
    @task = @scenario.task
    @ids = { "id" => @task.id }
  end

  def statements(n) = Array.new(n) { |i| { "kind" => "warning", "statement" => "Caution #{i}" } }

  def post_tags(op, body, ids: @ids, valid_shape: true)
    call(op, token: @owner, key: new_key, ids: ids, body: body, check_request: valid_shape)
  end

  test "twenty-one tags in Add task refuse the command without creating anything" do
    assert_no_difference [ "Task.count", "TaskTag.count" ] do
      post_tags("add_task", { "title" => "Listen", "tags" => statements(21) }, ids: {}, valid_shape: false)
      assert_response :conflict
      assert_response_matches_contract
      assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    end
  end

  test "twenty-one tags in Edit contract leave both the task and its tags as they were" do
    before = @task.attributes
    body = { "title" => "Revised title", "details" => nil, "criteria" => [ { "text" => "Review", "kind" => "review" } ],
      "work_reference" => nil, "actions" => [], "minimum_strength_rank" => nil, "budget_cap" => nil, "tags" => statements(21) }
    post_tags("edit_contract", body, valid_shape: false)
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    assert_equal before, @task.reload.attributes
    assert_empty TaskTag.where(task_id: @task.id)
  end

  test "adding a single tag to twenty tags is a command refusal" do
    post_tags("add_task", { "title" => "Twenty tags", "tags" => statements(20) }, ids: {})
    assert_response :ok
    id = response.parsed_body.dig("result", "task_id")
    post_tags("add_tag", { "kind" => "blocked", "statement" => "Needs a decision." }, ids: { "id" => id })
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "invalid_state", response.parsed_body.dig("refusal", "code")
    assert_equal 20, TaskTag.where(task_id: id).count
  end

  test "the transport refuses a batch of more than two hundred entries" do
    post_tags("add_task", { "title" => "Oversized", "tags" => statements(201) }, ids: {}, valid_shape: false)
    assert_response :unprocessable_entity
    assert_equal "invalid", response.parsed_body.dig("error", "code")
  end
end
