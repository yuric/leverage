require "test_helper"
require_relative "../support/http_calls"

# Release acceptance: "Every outward action the orchestrator approved appears
# under Decided for you." The orchestrator approves two actions of one task
# through the real job commands, and the owner approves a third; the owner's
# Decided for you read lists the two, each naming the orchestrator seat, and
# not the owner's (AP-31 to AP-35). The why is the approval job's reason,
# which the task page keeps on the action's check.
class DecidedForYouTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  PUBLISH = { "kind" => "publish", "description" => "Publish the sample page." }.freeze
  SEND = { "kind" => "send", "description" => "Send the sample review note." }.freeze
  NOTICE = { "kind" => "send", "description" => "Send the sample launch notice." }.freeze
  CONTRACT = {
    "title" => "Prepare the sample page", "details" => "Use the reviewed sample data.\n\nUse the figures in the sample brief.",
    "criteria" => [ { "kind" => "build", "text" => "The sample page matches the brief." },
                    { "kind" => "review", "text" => "An independent reviewer agrees." } ],
    "work_reference" => "~/work/sample-page", "minimum_strength_rank" => nil, "budget_cap" => nil
  }.freeze

  setup do
    @scenario = Scenario.new(lease_length_seconds: 600)
    @owner = @scenario.owner_token
    @builder = @scenario.seat(role: "builder", credential: @scenario.credential(provider: "claude"))
    @reviewer = @scenario.seat(role: "reviewer", credential: @scenario.credential(provider: "codex"))
    @orchestrator = @scenario.orchestrator
    @scenario.rule(key: "orchestrator_approves_actions", origin: "shipped")
  end

  test "both actions the orchestrator approved are listed with the seat that decided, the task page keeps each approval's reason, and the owner's approval is not listed" do
    actions = [ PUBLISH, SEND, NOTICE ]
    task_id = add_task(actions)
    complete_contract(task_id, actions)
    claim_task(task_id)
    submit_task(task_id)
    pass_review(start_review(task_id))
    ids = task_page(task_id).fetch("actions").to_h { |action| [ action.fetch("description"), action.fetch("id") ] }
    publish_id, send_id, notice_id = actions.map { |action| ids.fetch(action.fetch("description")) }
    reasons = { publish_id => "The contract names this page and the review found it matches the brief.",
                send_id => "The contract names this note and its readers." }

    checks = {}
    [ publish_id, send_id, notice_id ].each do |action_id|
      job = claim_job
      assert_equal action_id, job.dig("input", "action_id")
      checks[action_id] = job.dig("input", "rule_check_id")
      if reasons.key?(action_id)
        finish_job(job.fetch("job_id"), "approve", reasons.fetch(action_id))
      else
        finish_job(job.fetch("job_id"), "pass_to_owner", "The launch notice names no audience.")
      end
    end
    assert_equal "requested", action_state(task_id, notice_id)
    completed("approve_action", @owner, ids: { "id" => notice_id })

    page = task_page(task_id)
    assert_equal [ [ publish_id, "seat", @orchestrator.id ], [ send_id, "seat", @orchestrator.id ],
                   [ notice_id, "owner", @scenario.owner.id ] ],
      page.fetch("actions").map { |action| action.values_at("id", "approved_by_kind", "approved_by_id") }

    rows = decisions
    assert_equal [ send_id, publish_id ], rows.map { |row| row.fetch("action_id") }, "newest first, and no owner approval"
    rows.each do |row|
      assert_equal [ "approval", task_id, CONTRACT.fetch("title"), @orchestrator.id ],
        row.values_at("kind", "task_id", "task_title", "seat_id")
      action_id = row.fetch("action_id")
      check = page.fetch("rule_checks").find { |candidate| candidate.fetch("id") == checks.fetch(action_id) }
      assert_equal [ "applied", reasons.fetch(action_id) ], check.values_at("result", "reason")
    end
    assert_equal [ "Publish the sample page.", "Send the sample review note." ], rows.map { |row| row.fetch("summary") }.reverse
    refute_includes rows.map { |row| row.fetch("action_id") }, notice_id
  end

  private

  def token(seat) = @scenario.token_for(seat)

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
  def decisions = exchange("list_decisions", @owner).fetch("decisions")

  def action_state(task_id, action_id)
    task_page(task_id).fetch("actions").find { |action| action.fetch("id") == action_id }.fetch("state")
  end

  def add_task(actions)
    body = CONTRACT.slice("title", "details", "work_reference").merge("state" => "backlog", "priority" => "normal", "actions" => actions)
    completed("add_task", @owner, body: body).fetch("task_id")
  end

  def complete_contract(task_id, actions)
    completed("complete_contract", @owner, ids: { "id" => task_id }, body: CONTRACT.merge("actions" => actions))
  end

  def claim_task(task_id)
    assert_equal task_id, completed("claim_next_task", token(@builder)).dig("task", "id")
    acknowledge(task_id, @builder, "task")
  end

  def acknowledge(id, seat, kind)
    ids = { "id" => id }
    briefing = exchange("get_#{kind}_briefing", token(seat), ids: ids).fetch("briefing")
    completed("acknowledge_#{kind}_briefing", token(seat), ids: ids, body: { "briefing_hash" => briefing.fetch("hash") })
  end

  def submit_task(task_id)
    criterion = task_page(task_id).fetch("criteria").find { |row| row.fetch("kind") == "build" }
    ids = { "id" => task_id, "cid" => criterion.fetch("id") }
    completed("start_criterion", token(@builder), ids: ids)
    completed("pass_criterion", token(@builder), ids: ids,
      body: { "evidence" => { "kind" => "link", "value" => "https://example.test/sample-page" } })
    completed("submit_task", token(@builder), ids: { "id" => task_id },
      body: { "handoff_note" => "Checked the sample figures.", "work_reference" => nil })
  end

  def start_review(task_id)
    review = completed("claim_next_review", token(@reviewer)).fetch("review")
    assert_equal task_id, review.fetch("task_id")
    acknowledge(review.fetch("id"), @reviewer, "review")
    review.fetch("id")
  end

  def pass_review(review_id)
    completed("give_verdict", token(@reviewer), ids: { "id" => review_id },
      body: { "verdict" => "passed", "failed_criteria" => [], "notes" => "The sample meets the contract.", "tokens" => 10, "spend" => 0 })
  end

  def claim_job
    job = completed("claim_next_job", token(@orchestrator))
    assert_equal "approval", job.fetch("kind")
    job
  end

  def finish_job(job_id, decision, reason)
    completed("submit_job_result", token(@orchestrator), ids: { "id" => job_id },
      body: { "result" => { "decision" => decision, "reason" => reason }, "tokens" => 10, "spend" => 0 })
  end
end
