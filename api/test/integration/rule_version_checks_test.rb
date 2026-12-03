require "test_helper"
require_relative "../support/http_calls"

# Release acceptance: "Editing a rule creates a new version. Earlier checks
# still show the version they ran against." One task is checked by the
# acceptance-criteria rule, the owner saves the rule over HTTP, and the task
# is checked again: the task page read names version 1 on the earlier check
# and version 2 on the later one (PRD L342, L911; RD-5, RD-6).
class RuleVersionChecksTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  CONTRACT = {
    "title" => "Prepare the sample page", "details" => "Use the reviewed sample data.\n\nUse the figures in the sample brief.",
    "criteria" => [ { "kind" => "build", "text" => "The sample page matches the brief." },
                    { "kind" => "build", "text" => "The sample figures add up." },
                    { "kind" => "review", "text" => "An independent reviewer agrees." } ],
    "actions" => [], "work_reference" => "~/work/sample-page", "minimum_strength_rank" => nil, "budget_cap" => nil
  }.freeze

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner_token
    @rule = @scenario.rule(key: "acceptance_criteria", origin: "shipped")
  end

  test "a check made before the owner saves a rule keeps version 1 on the task page, and the next check runs on version 2" do
    first_version = @scenario.current_version(@rule)
    task_id = completed("add_task", @owner, body: CONTRACT.slice("title", "details", "work_reference")
      .merge("state" => "backlog", "priority" => "normal", "actions" => [])).fetch("task_id")
    completed("complete_contract", @owner, ids: { "id" => task_id }, body: CONTRACT)
    assert_equal "ready", task_page(task_id).dig("task", "state")

    before = rule_row.fetch("version")
    completed("save_rule", @owner, ids: { "id" => @rule.id }, body: {
      "name" => before.fetch("name"), "instruction" => nil, "parameters" => { "minimum_count" => 3 },
      "scope" => { "kind" => "all_tasks", "project_ids" => [], "action_kinds" => [] }, "on_fail" => "block",
      "route" => "owner", "queue_timeout_seconds" => nil, "run_timeout_seconds" => nil
    })
    saved = rule_row
    second_version = @scenario.current_version(@rule)
    refute_equal first_version.id, second_version.id
    assert_equal [ 2, second_version.id, { "minimum_count" => 3 } ],
      [ saved.dig("rule", "current_version"), saved.dig("version", "id"), saved.dig("version", "parameters") ]

    completed("edit_contract", @owner, ids: { "id" => task_id }, body: CONTRACT)
    completed("complete_contract", @owner, ids: { "id" => task_id }, body: CONTRACT)

    page = task_page(task_id)
    assert_equal "backlog", page.dig("task", "state"), "the stricter version blocks the second move to Ready"
    checks = page.fetch("rule_checks").select { |check| check.fetch("rule_id") == @rule.id }
    assert_equal [ [ first_version.id, 1, "passed" ], [ second_version.id, 2, "failed" ] ],
      checks.map { |check| check.values_at("rule_version_id", "version", "result") }
    first, second = checks
    assert_operator Time.iso8601(first.fetch("version_saved_at")), :<, Time.iso8601(second.fetch("version_saved_at"))
    assert_equal [ first_version.id, second_version.id ],
      RuleCheck.where(task_id: task_id, rule_id: @rule.id).order(:created_at).pluck(:rule_version_id)
  end

  private

  def exchange(operation, bearer, status: 200, **options)
    call(operation, token: bearer, **options)
    assert_equal status, response.status, operation
    assert_response_matches_contract
    response.parsed_body
  end

  def completed(operation, bearer, **options)
    body = exchange(operation, bearer, key: new_key, **options)
    assert_equal "completed", body.fetch("outcome"), operation
    body.fetch("result")
  end

  def task_page(task_id) = exchange("get_task", @owner, ids: { "id" => task_id })

  def rule_row
    exchange("list_rules", @owner).fetch("rules").find { |row| row.dig("rule", "id") == @rule.id }
  end
end
