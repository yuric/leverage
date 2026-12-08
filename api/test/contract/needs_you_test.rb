require_relative "contract_helper"

# needs_you.json: every Needs you item, its choices and the facts it stores
# (plan DB-33). The PRD's Needs you choices table is compared with it by
# scripts/check_contract_tables.py.
class NeedsYouTest < Minitest::Test
  include ContractTestHelpers

  def items = Leverage::Contract.needs_you.fetch("items")
  def item(name) = items.find { |entry| entry["item"] == name }
  def operation(id) = registry["operations"].find { |op| op["operation_id"] == id }

  # The choices an item offers when the named conditions hold.
  def offered(name, conditions)
    item(name)["choices"].select { |choice| choice["when"].nil? || conditions.include?(choice["when"]) }
                         .map { |choice| choice["choice"] }
  end

  def test_validates_against_its_meta_schema
    assert_empty meta_errors("needs_you", Leverage::Contract.needs_you)
  end

  def test_items_equal_the_registry_items
    assert_equal registry["needs_you_items"], items.map { |entry| entry["item"] }
  end

  def test_about_and_hold_reason_are_registered_and_match_the_registry
    holds = registry["hold_reasons"]
    items.each do |entry|
      assert_includes Leverage::Contract.list("inbox_about_kinds"), entry["about"], entry["item"]
      next if entry["hold_reason"].nil?

      hold = holds.find { |row| row["reason"] == entry["hold_reason"] }
      refute_nil hold, entry["item"]
      sharing = items.select { |other| other["hold_reason"] == entry["hold_reason"] }
      if sharing.size == 1
        assert_equal entry["item"], hold["needs_you_item"], entry["item"]
      else
        # FR-065: one credential hold opens a different item for each kind of
        # credential; the registry's row names the login's.
        assert_equal %w[api_token login], sharing.map { |other| other["credential_kind"] }.sort, entry["item"]
        login = sharing.find { |other| other["credential_kind"] == "login" }
        assert_equal login["item"], hold["needs_you_item"], entry["item"]
      end
    end
    holds.each do |hold|
      next if hold["needs_you_item"].nil?

      assert_equal hold["reason"], item(hold["needs_you_item"])["hold_reason"], hold["reason"]
    end
  end

  # FR-065, ADR 0024 item 13: a token that stops working offers Verify and
  # Remove, never Sign in again, and stores the credential it names.
  def test_a_token_that_stopped_working_offers_verify_and_remove
    entry = item("token_stopped")
    refute_nil entry, "no item token_stopped"
    assert_equal %w[task credential_signed_out api_token], entry.values_at("about", "hold_reason", "credential_kind")
    assert_equal [ %w[verify verify_credential], %w[remove remove_credential], %w[other add_task_comment] ],
      entry["choices"].map { |choice| choice.values_at("choice", "operation_id") }
    assert_equal({ "type" => "object", "additionalProperties" => false,
                   "properties" => { "credential_id" => { "type" => "string", "format" => "uuid" } },
                   "required" => [ "credential_id" ] }, entry["facts"])
    assert_equal "login", item("account_signed_out")["credential_kind"]
  end

  # FR-038 ("Hold until one connects"): a picture prompt with no image tool
  # waits in Blocked under no_image_tool, which Complete contract opens and a
  # declaration of image_tool, turning on a seat that declared it, or Cancel,
  # closes.
  def test_a_picture_prompt_waits_for_an_image_tool
    hold = registry["hold_reasons"].find { |entry| entry["reason"] == "no_image_tool" }
    refute_nil hold, "no hold reason no_image_tool"
    assert_equal [ "no_lease", true, "wait_owner", "no_image_tool" ], hold.values_at("lease_clock", "in_blocked", "step", "needs_you_item")
    assert_equal [ %w[open_agents] + [ nil ], %w[cancel cancel_task], %w[other add_task_comment] ],
      item("no_image_tool")["choices"].map { |choice| choice.values_at("choice", "operation_id") }
    assert_includes Leverage::Contract.list("seat_capabilities"), "image_tool"
    rows = Leverage::Contract.state_machine.fetch("groups").flat_map { |group| group.fetch("rows") }
    assert_equal %w[complete_contract], rows.select { |row| row["holds_opened"].include?("no_image_tool") }.map { |row| row["command"] }.uniq
    assert_equal %w[cancel change_seat declare_capabilities],
      rows.select { |row| row["holds_closed"].include?("no_image_tool") }.map { |row| row["command"] }.uniq.sort
  end

  def test_choices_are_registered_and_name_an_owner_call
    items.each do |entry|
      choices = entry["choices"].map { |choice| choice["choice"] }
      assert_empty duplicates(choices), entry["item"]
      entry["choices"].each do |choice|
        assert_includes Leverage::Contract.list("inbox_choices"), choice["choice"], entry["item"]
        if choice["choice"] == "open_agents"
          assert_includes %w[agent_restart_failed reclaimed_task_waiting no_image_tool], entry["item"]
          assert_nil choice["operation_id"]
        elsif choice["choice"] == "open_task"
          assert_includes %w[reclaimed_task_waiting app_change_failed wait_cancelled], entry["item"]
          assert_nil choice["operation_id"]
        elsif %w[update_payment_method open_subscription].include?(choice["choice"])
          assert_equal "subscription_payment_failed", entry["item"]
          assert_nil choice["operation_id"]
        else
          op = operation(choice["operation_id"])
          refute_nil op, "#{entry["item"]}: #{choice["operation_id"]}"
          assert_equal "owner", op["tag"], choice["operation_id"]
        end
        assert(choice["when"].nil? || registry["guards"].include?(choice["when"]), "#{entry["item"]}: #{choice["when"]}")
      end
      refute_nil entry["closes"], "#{entry["item"]} offers no choice and says nothing of how it closes" if choices.empty?
    end
  end

  def test_every_numbered_owner_command_accepts_the_same_displayed_option_binding
    document = Leverage::Contract.openapi
    operations = items.flat_map { |entry| entry.fetch("choices") }
      .flat_map { |choice| choice.values_at("operation_id", "settle_operation_id") }.compact.uniq
    operations.each do |id|
      route = operation(id)
      body = document.dig("paths", route.fetch("path"), route.fetch("method").downcase,
        "requestBody", "content", "application/json", "schema")
      refute_nil body, "#{id} has no request body for the option binding"
      if body.key?("$ref")
        component = body.fetch("$ref").split("/").last
        body = document.dig("components", "schemas", component)
      end
      assert_equal({ "$ref" => "#/components/schemas/SolutionBinding" }, body.dig("properties", "binding"), id)
    end

    navigation = operation("get_inbox_navigation")
    parameters = document.dig("paths", navigation.fetch("path"), "get", "parameters")
    assert_equal %w[choice revision], parameters.select { |param| param["in"] == "query" && param["required"] }.map { |param| param.fetch("name") }.sort
  end

  def test_a_stopped_action_offers_override_only_when_a_check_stopped_it
    refute_includes offered("stopped_action", %w[no_action_started]), "override_once"
    assert_includes offered("stopped_action", %w[no_action_started stopped_by_check]), "override_once"
    refute_includes offered("stopped_action", %w[stopped_by_check]), "return_for_rework"
  end

  def test_question_access_and_owner_mention_facts_store_only_references
    ids = {
      "question_passed_on" => %w[question_id],
      "access_request" => %w[access_request_id asking_seat_id],
      "agent_mentioned_you" => %w[seat_id mention_ids]
    }
    ids.each do |kind, keys|
      facts = items.find { |item| item.fetch("item") == kind }.fetch("facts")
      assert_equal keys.sort, facts.fetch("properties").keys.sort
      assert_equal false, facts.fetch("additionalProperties")
      facts.fetch("properties").each_value { |property| assert_equal "uuid", property.fetch("items", property).fetch("format") }
    end
  end

  def test_facts_are_closed_object_schemas
    items.each do |entry|
      facts = entry["facts"]
      assert JSONSchemer.valid_schema?(facts.merge("$schema" => "https://json-schema.org/draft/2020-12/schema")), entry["item"]
      assert_equal "object", facts["type"], entry["item"]
      assert_equal false, facts["additionalProperties"], entry["item"]
      optional = entry["item"] == "app_change_failed" ? [ "request_id" ] : []
      assert_equal optional, (facts["properties"].keys - facts["required"]).sort, entry["item"]
      assert_empty facts["required"] - facts["properties"].keys, entry["item"]
      facts["properties"].each do |name, schema|
        next unless Array(schema["type"]).include?("string")

        assert(schema.key?("enum") || schema["format"] == "uuid", "#{entry["item"]}.#{name} is free text")
      end
    end
  end

  def test_an_unconfirmed_action_stores_what_the_owner_is_told
    assert_equal %w[action_ids approved_by_id approved_by_kind builder_announced_start],
      item("unconfirmed_action")["facts"]["properties"].keys.sort
  end

  # UX-16: an agent's task whose check fails tells the owner, who completes
  # the contract, asks a planner to draft it, or cancels.
  def test_an_agent_task_that_needs_its_contract
    entry = item("agent_task_incomplete")
    refute_nil entry, "no item agent_task_incomplete"
    assert_equal [ "task", nil ], entry.values_at("about", "hold_reason")
    assert_equal %w[complete_contract draft_contract cancel_task add_task_comment], entry["choices"].map { |choice| choice["operation_id"] }
    assert_equal %w[seat_id], entry.dig("facts", "required")
    refute_nil entry["closes"]
  end

  # FR-017 to FR-019, FR-023: a failed subscription payment. The Mac app
  # opens and closes the item from the subscription's state on the owner's
  # Mac, so it stores no fact: the plan, amount and dates stay off the log.
  def test_a_subscription_payment_that_did_not_go_through
    entry = item("subscription_payment_failed")
    refute_nil entry, "no item subscription_payment_failed"
    assert_equal [ "workspace", nil, "app" ], entry.values_at("about", "hold_reason", "opened_by")
    assert_equal [ [ "update_payment_method", nil, nil ], [ "open_subscription", nil, nil ] ],
      entry["choices"].map { |choice| choice.values_at("choice", "operation_id", "when") }
    assert_equal({ "type" => "object", "additionalProperties" => false, "properties" => {}, "required" => [] }, entry["facts"])
    refute_nil entry["closes"]
    assert_includes entry["prd_item"].downcase, "subscription", "FR-025: Leverage's own items say subscription"
  end

  # An item the app opens is never written by the server: no other contract
  # file names it, so no event, trace, state table row or read can carry it.
  def test_an_item_the_app_opens_is_named_only_by_the_registry_and_this_file
    names = app_opened_needs_you_items.map { |entry| entry["item"] }
    refute_empty names
    Dir.glob(File.join(CONTRACT_ROOT, "**", "*.json")).each do |path|
      next if %w[registry.json needs_you.json].include?(File.basename(path))

      text = File.read(path)
      names.each { |name| refute_includes text, name, "#{path} names #{name}" }
    end
  end

  # UX-14: the workspace cap on open tasks agents added; no choice, it
  # closes on its own.
  def test_agents_at_the_task_limit
    entry = item("agent_tasks_at_limit")
    refute_nil entry, "no item agent_tasks_at_limit"
    assert_equal [ "workspace", nil ], entry.values_at("about", "hold_reason")
    assert_equal [ %w[other add_inbox_note] ], entry["choices"].map { |choice| choice.values_at("choice", "operation_id") }
    assert_includes entry["closes"], "fewer than 50"
  end
end
