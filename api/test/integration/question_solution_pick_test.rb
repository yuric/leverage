require "test_helper"
require_relative "../support/http_calls"

# docs/directing/PRD.md, Solutions: "Picking solution 2 of a question passed
# on answers it with that text." Over HTTP, as the Mac does it: a builder
# asks a blocking question with two solutions, the orchestrator passes it
# on, the owner sends answer_question bound to the second solution exactly
# as the inbox offered it, and the builder reads that answer once its hold
# has closed.
class QuestionSolutionPickHttpTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  SOLUTIONS = [ { "text" => "Use the blue sample." }, { "text" => "Use the green sample." } ].freeze
  QUESTION = { "text" => "Which sample should I use?", "assumption" => "Use the first sample.", "blocking" => true,
               "solutions" => SOLUTIONS }.freeze
  CONTRACT = {
    "title" => "Prepare the sample page", "details" => "Use the reviewed sample data.\n\nUse the figures in the sample brief.",
    "criteria" => [ { "kind" => "build", "text" => "The sample page matches the brief." },
                    { "kind" => "review", "text" => "An independent reviewer agrees." } ],
    "work_reference" => "~/work/sample-page", "minimum_strength_rank" => nil, "budget_cap" => nil
  }.freeze

  setup do
    @scenario = Scenario.new(lease_length_seconds: 600)
    @scenario.rule(key: "ask_orchestrator_first", origin: "shipped")
    @owner = @scenario.owner_token
    @builder = @scenario.seat(role: "builder", credential: @scenario.credential(provider: "claude"))
    @orchestrator = @scenario.orchestrator
  end

  test "the owner's pick of solution 2 answers the question with its text, closes the hold and reaches the builder" do
    task_id, question_id = ask_blocking_question
    finish_job(claim_job("question"), { "outcome" => "passed_on", "answer" => nil, "basis" => nil })

    item = inbox.sole
    assert_equal [ "question_passed_on", question_id ], [ item.fetch("kind"), item.dig("facts", "question_id") ]
    offered = item.fetch("solutions")
    assert_equal [ "answer", "answer", "other" ], offered.pluck("choice")
    second = offered.fetch(1)
    assert_equal "Use the green sample.", second.fetch("text")
    hold = task_page(task_id).fetch("holds").sole
    assert_equal [ "owner_question", nil ], hold.values_at("reason", "closed_at")

    binding = { "item_id" => item.fetch("id"), "revision" => item.fetch("revision"), "choice" => second.fetch("choice"),
                "shown_values" => second.fetch("shown_values") }
    # The binding holds the request to the option shown: another answer under it runs nothing.
    refused_binding(question_id, "Use the blue sample.", binding)
    completed("answer_question", @owner, ids: { "id" => question_id },
      body: { "answer" => second.dig("shown_values", "answer"), "binding" => binding })

    assert_empty inbox
    closed = task_page(task_id).fetch("holds").sole
    assert_equal hold.fetch("id"), closed.fetch("id")
    refute_nil closed.fetch("closed_at")
    assert_equal [ "resume", task_id ], next_item(@builder)
    acknowledge(task_id)
    assert_equal [ "answer", question_id ], next_item(@builder)
    body = exchange("get_question", token(@builder), ids: { "id" => task_id, "qid" => question_id })
    assert_equal [ "answered", "Use the green sample.", "owner" ], body.values_at("outcome", "answer", "basis")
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

  def refused_binding(question_id, answer, binding)
    before = @scenario.workspace.reload.last_seq
    body = exchange("answer_question", @owner, status: 409, key: new_key, ids: { "id" => question_id },
      body: { "answer" => answer, "binding" => binding })
    assert_equal "invalid_state", body.dig("refusal", "code")
    assert_equal before, @scenario.workspace.reload.last_seq
  end

  def task_page(task_id) = exchange("get_task", @owner, ids: { "id" => task_id })
  def inbox = exchange("list_inbox", @owner).fetch("items")
  def next_item(seat) = exchange("get_next", token(seat), query: { "wait" => 0 }).values_at("kind", "id")

  def ask_blocking_question
    task_id = completed("add_task", @owner,
      body: CONTRACT.slice("title", "details", "work_reference").merge("state" => "backlog", "priority" => "normal", "actions" => []))
      .fetch("task_id")
    completed("complete_contract", @owner, ids: { "id" => task_id }, body: CONTRACT.merge("actions" => []))
    assert_equal task_id, completed("claim_next_task", token(@builder)).dig("task", "id")
    acknowledge(task_id)
    [ task_id, completed("ask_question", token(@builder), ids: { "id" => task_id }, body: QUESTION).fetch("question_id") ]
  end

  def acknowledge(task_id)
    ids = { "id" => task_id }
    briefing = exchange("get_task_briefing", token(@builder), ids: ids).fetch("briefing")
    completed("acknowledge_task_briefing", token(@builder), ids: ids, body: { "briefing_hash" => briefing.fetch("hash") })
  end

  def claim_job(kind)
    assert_equal [ "job", nil ], next_item(@orchestrator)
    job = completed("claim_next_job", token(@orchestrator))
    assert_equal kind, job.fetch("kind")
    job.fetch("job_id")
  end

  def finish_job(job_id, result)
    completed("submit_job_result", token(@orchestrator), ids: { "id" => job_id },
      body: { "result" => result, "tokens" => 10, "spend" => 0 })
  end
end
