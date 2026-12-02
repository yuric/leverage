require_relative "contract_helper"

# The shapes shared by HTTP clients, the runner and MCP for FR-125 to FR-154.
class DirectingOpenapiTest < Minitest::Test
  include ContractTestHelpers

  def schemas = Leverage::Contract.openapi.dig("components", "schemas")
  def validator(name) = JSONSchemer.openapi(Leverage::Contract.openapi).ref("#/components/schemas/#{name}")
  def id(number) = format("00000000-0000-4000-8000-%012d", number)

  def test_chat_posts_and_replies_apply_the_transport_bound_before_the_command_checks_trimmed_text
    %w[PostChatMessageRequest MentionReplyRequest ReplyToAgentMentionRequest].each do |name|
      shape = validator(name)
      example = schemas.fetch(name).fetch("examples").first
      assert shape.valid?(example.merge("text" => "  #{'x' * 4000}  ")), name
      assert shape.valid?(example.merge("text" => "\nA\nB\t")), name
      assert shape.valid?(example.merge("text" => "x" * 8000)), name
      refute shape.valid?(example.merge("text" => "x" * 8001)), name
      assert shape.valid?(example.merge("text" => " \n\t")), name
      assert shape.valid?(example.merge("text" => "")), name
    end
  end

  def test_owner_inbox_status_and_activity_notes_are_optional_and_erased_notes_keep_their_identity
    inbox = schemas.fetch("InboxItem")
    assert_equal({ "$ref" => "#/components/schemas/AccessResponse" }, inbox.dig("properties", "latest_response", "anyOf")&.first)
    refute_includes inbox.fetch("required"), "latest_response"
    page = schemas.fetch("EventsPage")
    assert_equal "#/components/schemas/InboxNote", page.dig("properties", "notes", "items", "$ref")
    refute_includes page.fetch("required"), "notes"
    note = schemas.fetch("InboxNote").fetch("examples").first
    assert validator("EventsPage").valid?({ "events" => [], "next_after_seq" => 0, "notes" => [ note.merge("text" => nil) ] })
    refute validator("InboxNote").valid?(note.merge("text" => ""))
    refute validator("InboxNote").valid?(note.except("id"))
    refute schemas.fetch("Event").fetch("properties").key?("notes")
    refute schemas.fetch("AccessRequest").fetch("properties").key?("notes")
  end

  def test_owner_status_distinguishes_an_ended_attempt_from_the_same_mention_after_ask_again
    shape = validator("OwnerMentionStatus")
    example = schemas.fetch("OwnerMentionStatus").fetch("examples").first
    %w[interrupted timed_out].each do |ending|
      waiting = example.merge("state" => "waiting", "ending" => ending)
      assert shape.valid?(waiting.merge("can_ask_again" => true))
      assert shape.valid?(waiting.merge("can_ask_again" => false))
      refute shape.valid?(waiting.except("can_ask_again"))
      refute shape.valid?(waiting.merge("state" => "withdrawn", "can_ask_again" => true))
    end
    refute shape.valid?(example.merge("ending" => nil, "can_ask_again" => true))
  end

  def test_cost_can_bind_the_report_to_one_claimed_job_or_use_the_existing_task_request
    shape = validator("ReportCostRequest")
    report = { "tokens" => 12, "spend" => 0.25 }
    assert shape.valid?(report)
    assert shape.valid?(report.merge("job_id" => "00000000-0000-4000-8000-000000000001"))
    refute shape.valid?(report.merge("job_id" => "the current task"))
  end

  def test_blocking_questions_and_access_accept_legacy_requests_and_two_or_three_solutions
    { "AskQuestionRequest" => { "text" => "Which?", "assumption" => "First", "blocking" => true },
      "RequestAccessRequest" => { "description" => "Open fixture" } }.each do |name, legacy|
      shape = validator(name)
      entry = { "text" => "First" }
      entry["settles"] = false if name == "RequestAccessRequest"
      assert shape.valid?(legacy), name
      [ 2, 3 ].each { |n| assert shape.valid?(legacy.merge("solutions" => Array.new(n, entry))), name }
      [ 0, 1, 4 ].each { |n| refute shape.valid?(legacy.merge("solutions" => Array.new(n, entry))), name }
      refute shape.valid?(legacy.merge("solutions" => [ entry, entry.merge("text" => "x" * 201) ]))
      refute shape.valid?(legacy.merge("solutions" => [ entry, entry.except("settles") ])) if entry.key?("settles")
    end
  end

  def test_delegation_and_new_task_requests_identify_one_mentioned_agent
    shape = validator("PostChatMessageRequest")
    one = { "text" => "Please handle this", "mentioned_seat_ids" => [ id(2) ] }
    assert shape.valid?(one)
    assert shape.valid?(one.merge("task_id" => id(1), "delegate" => true))
    assert shape.valid?(one.merge("new_task_request" => { "project_id" => nil }))
    refute shape.valid?(one.merge("delegate" => true))
    [ [], [ id(2), id(3) ] ].each do |ids|
      refute shape.valid?(one.merge("mentioned_seat_ids" => ids, "task_id" => id(1), "delegate" => true))
      refute shape.valid?(one.merge("mentioned_seat_ids" => ids, "new_task_request" => { "project_id" => nil }))
    end
  end

  def test_mentions_use_typed_targets_and_keep_the_outcome_for_each_entry
    shape = validator("MentionReplyRequest")
    reply = { "attempt_id" => id(1), "text" => "Answer" }
    targets = [ { "alias" => "owner" }, { "alias" => "orchestrator" }, { "seat_id" => id(2) } ]
    assert shape.valid?(reply.merge("mentions" => targets))
    [ "@name", { "alias" => "name" }, targets.first.merge(targets.last) ].each do |invalid|
      refute shape.valid?(reply.merge("mentions" => [ invalid ]))
    end
    refute shape.valid?(reply.merge("mentions" => targets * 2))
    refute shape.valid?(reply.except("attempt_id"))
    result = validator("MentionEntryOutcome")
    assert result.valid?({ "target" => targets[2], "outcome" => "admitted", "mention_id" => id(3) })
    assert result.valid?({ "target" => targets[0], "outcome" => "mention_limit", "mention_id" => nil })
    refute result.valid?({ "target" => targets[0], "outcome" => "mention_limit", "mention_id" => id(3) })
  end

  def test_interrupted_attempt_reports_do_not_require_or_accept_another_held_subject
    %w[LimitReport SignOutReport].each do |name|
      shape = validator(name)
      normal = schemas.fetch(name).fetch("examples").first
      assert shape.valid?(normal)
      attempt = normal.except("task_id", "review_id", "job_id").merge("mention_attempt_id" => id(9))
      assert shape.valid?(attempt)
      %w[task_id review_id job_id].each { |other| refute shape.valid?(attempt.merge(other => id(4))) }
      refute shape.valid?(attempt.except("mention_attempt_id"))
    end
  end

  def test_access_request_ids_are_required_on_a_new_result_and_stored_legacy_results_still_read
    shape = validator("AccessRequestedCompleted")
    current = schemas.fetch("AccessRequestedCompleted").fetch("examples").first
    assert shape.valid?(current)
    %w[access_request_id asking_seat_id hold_id].each do |field|
      refute shape.valid?(current.merge("result" => current.fetch("result").except(field)))
    end
    assert shape.valid?(current.merge("result" => nil))
  end

  def test_answer_identifies_access_without_depending_on_a_lease_and_keeps_older_question_answers
    shape = validator("NextItem")
    legacy = { "kind" => "answer", "id" => id(1), "review_id" => nil }
    assert shape.valid?(legacy)
    access = legacy.merge("answer_kind" => "access", "task_id" => id(2))
    assert shape.valid?(access)
    refute shape.valid?(access.except("task_id"))
    refute shape.valid?(access.merge("kind" => "none"))
  end

  def test_each_bound_choice_can_express_the_values_from_the_choice_authority
    items = Leverage::Contract.needs_you.fetch("items")
    choices = registry.fetch("lists").fetch("inbox_choices")
    { "SolutionBinding" => "choice", "InboxSolution" => "choice", "ProposeSolutionsJobResult" => "recommended_choice" }.each do |name, key|
      assert_equal choices, schemas.fetch(name).fetch("properties").fetch(key).fetch("enum"), name
    end
    assert_equal choices, schemas.dig("InboxItem", "properties", "recommended_choice", "anyOf", 0, "enum")
    logged_items = items.filter_map { |item| item.fetch("item") unless item["opened_by"] == "app" }
    assert_equal logged_items, schemas.dig("SolutionsMaterial", "properties", "kind", "enum")
    offered_values = items.flat_map { |item| item["choices"].flat_map { |choice| choice.fetch("values") } }
    assert_equal offered_values.uniq.sort, schemas.fetch("SolutionValues").fetch("properties").keys.sort
    assert_equal %w[item_id revision choice shown_values].sort, schemas.fetch("SolutionBinding").fetch("required").sort
    refute validator("SolutionValues").valid?({ "budget" => -1 })
    refute validator("SolutionValues").valid?({ "budget_cap" => 100_000_000 })
  end

  def test_tag_and_view_shapes_share_their_fixed_values_with_the_registry
    lists = registry.fetch("lists")
    { [ "WorkspaceLabel", "colour" ] => "label_colours", [ "SavedView", "layout" ] => "view_layouts",
      [ "SavedView", "grouping" ] => "view_groupings", [ "SavedView", "sorting" ] => "view_sortings",
      [ "FloorCard", "state" ] => "floor_states", [ "TaskTag", "kind" ] => "tag_kinds",
      [ "TaskTag", "state" ] => "tag_states" }.each do |(component, field), list|
      assert_equal lists.fetch(list), schemas.fetch(component).fetch("properties").fetch(field).fetch("enum")
    end
    tag = validator("TagInput")
    assert tag.valid?({ "kind" => "blocked", "target_task_id" => id(4) })
    assert tag.valid?({ "kind" => "warning", "statement" => "Check fixture" })
    refute tag.valid?({ "kind" => "blocked", "target_task_id" => id(4), "statement" => "Both" })
    refute tag.valid?({ "kind" => "warning" })
  end

  def test_floor_reports_an_open_reply_attempt_and_a_task_total
    card = schemas.fetch("FloorCard").fetch("examples").first
    shape = validator("FloorCard")
    assert shape.valid?(card.merge("open_mention_attempt_id" => nil))
    refute shape.valid?(card.except("open_mention_attempt_id"))
    replying = card.merge("state" => "replying_in_chat", "open_mention_attempt_id" => id(1),
                          "reply_started_at" => "2026-01-01T00:00:00Z")
    assert shape.valid?(replying)
    refute shape.valid?(replying.merge("open_mention_attempt_id" => nil))
    refute shape.valid?(replying.merge("reply_started_at" => nil))

    work = schemas.fetch("FloorWork").fetch("examples").first
    assert validator("FloorWork").valid?(work.merge("spent" => 200_000))
    refute validator("FloorWork").valid?(work.merge("spent" => 100_000_000))
  end

  def test_blocked_offer_names_every_excluded_seat_without_duplicates
    shape = validator("OfferBlockedTaskRequest")
    assert shape.valid?({ "seat_ids" => [ id(1), id(2) ] })
    [ [], [ id(1), id(1) ] ].each { |ids| refute shape.valid?({ "seat_ids" => ids }) }
    refute shape.valid?({ "seat_id" => id(1) })
    receipt = Leverage::Contract.payload_schema("task.offered_again", 1)
    assert_equal receipt.dig("properties", "seat_ids"), schemas.dig("OfferBlockedTaskRequest", "properties", "seat_ids")
  end

  def test_mention_cost_keeps_the_run_ceiling_flag_optional_and_boolean
    report = { "attempt_id" => id(1), "spend" => 1, "tokens" => 3 }
    shape = validator("MentionCostRequest")
    assert shape.valid?(report)
    [ true, false ].each { |flag| assert shape.valid?(report.merge("run_ceiling_reached" => flag)) }
    refute shape.valid?(report.merge("run_ceiling_reached" => "true"))
  end

  def test_only_the_asking_seat_reads_an_access_response
    operation = Leverage::Contract.openapi.dig("paths", "/v1/tasks/{id}/access/{rid}", "get")
    assert_equal "asking_seat", operation.fetch("x-leverage-caller")
  end

  def test_agent_made_task_mentions_and_chat_do_not_expose_full_task_material
    shape = validator("MentionMaterial")
    examples = schemas.fetch("MentionMaterial").fetch("examples")
    assert_equal %w[agent chat task].sort, examples.map { |e| e.fetch("kind") }.sort
    examples.each { |e| assert shape.valid?(e) }
    task = examples.find { |e| e["kind"] == "task" }
    examples.reject { |e| e["kind"] == "task" }.each do |e|
      refute shape.valid?(e.merge("material" => task.fetch("material")))
    end
    chat = examples.find { |e| e["kind"] == "chat" }
    refute shape.valid?(chat.merge("previous" => Array.new(21, chat.fetch("opening_message"))))
  end
end
