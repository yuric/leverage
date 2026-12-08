require_relative "contract_helper"

# The Analytics owner read (docs/PRD.md FR-155 to FR-169;
# docs/analytics/PRD.md "Build order", step 1): get_analytics in the
# registry and openapi.json, its query, both answers and the closed values
# they share with the registry. Every expected list is read from
# registry.json, never typed here.
class AnalyticsContractTest < Minitest::Test
  include ContractTestHelpers

  PERIODS = %w[today last_7_days last_30_days last_90_days all_time].freeze
  SECTIONS = %w[meta throughput time waiting criteria reviews rule_checks interruptions spend agents outward_actions
    work_in_progress].freeze
  # The free-text strings the read may return (FR-168): the names and titles
  # the screen shows, a criterion's text (FR-160), and the request's own
  # time zone and drill value echoed back. Nothing else is unformatted text.
  FREE_TEXT = %w[name title text time_zone value].freeze
  # Words of the things FR-168 says the read never returns.
  FORBIDDEN = /payload|notes|prompt|email|secret|password|details|instructions|token(?!s\z)/

  def doc = Leverage::Contract.openapi
  def schemas = doc.fetch("components").fetch("schemas")

  def operation
    doc.fetch("paths").fetch("/v1/owner/analytics").fetch("get")
  end

  def parameters
    operation.fetch("parameters").to_h { |parameter| [ parameter.fetch("name"), parameter ] }
  end

  def analytics_components
    schemas.select { |name, _| name.start_with?("Analytics") }
  end

  def property(component, name) = schemas.fetch(component).fetch("properties").fetch(name)

  def enum_of(component, *path)
    node = schemas.fetch(component)
    path.each { |key| node = node.fetch("properties").fetch(key) }
    node = node.fetch("items") if node["type"] == "array"
    node.fetch("enum").compact
  end

  def test_the_registry_lists_get_analytics_as_an_owner_read
    entry = registry.fetch("operations").find { |op| op["operation_id"] == "get_analytics" }
    refute_nil entry, "get_analytics is not a registry operation"
    assert_equal({ "operation_id" => "get_analytics", "method" => "GET", "path" => "/v1/owner/analytics",
      "caller" => "owner", "commands" => [ "read" ], "tag" => "owner" }, entry)
  end

  def test_the_operation_is_a_stable_owner_read
    assert_equal "get_analytics", operation.fetch("operationId")
    assert_equal [ "owner" ], operation.fetch("tags")
    assert_equal "owner", operation.fetch("x-leverage-caller")
    assert_equal [ "read" ], operation.fetch("x-leverage-command")
    assert_equal [ { "ownerSession" => [] } ], operation.fetch("security")
    refute operation["x-provisional"], "the analytics read is final, not provisional"
    refute operation.key?("requestBody")
  end

  def test_the_query_names_the_period_the_time_zone_the_project_and_a_drill_down
    assert_equal %w[period time_zone project_id figure value], parameters.keys
    parameters.each_value { |parameter| assert_equal "query", parameter.fetch("in") }
    assert_equal [ true, true, false, false, false ], parameters.values.map { |p| p.fetch("required") }
    assert_equal PERIODS, parameters.fetch("period").fetch("schema").fetch("enum")
    assert_equal PERIODS, enum_of("AnalyticsMeta", "period")
    zone = parameters.fetch("time_zone").fetch("schema")
    assert_equal "string", zone.fetch("type")
    assert_operator zone.fetch("maxLength"), :<=, 64
    project = parameters.fetch("project_id").fetch("schema").fetch("oneOf")
    assert_equal [ { "type" => "string", "format" => "uuid" }, { "type" => "string", "const" => "none" } ], project
    assert_equal enum_of("AnalyticsTaskList", "figure"), parameters.fetch("figure").fetch("schema").fetch("enum")
  end

  def test_refusals_reuse_the_transport_errors
    responses = operation.fetch("responses")
    assert_equal %w[200 400 401 404 423], responses.keys.sort
    { "400" => "BadRequest", "401" => "Unauthenticated", "404" => "NotFound", "423" => "WorkspaceLocked" }.each do |code, name|
      assert_equal({ "$ref" => "#/components/responses/#{name}" }, responses.fetch(code), code)
    end
    answer = responses.fetch("200").fetch("content").fetch("application/json").fetch("schema")
    assert_equal [ { "$ref" => "#/components/schemas/Analytics" }, { "$ref" => "#/components/schemas/AnalyticsTaskList" } ],
      answer.fetch("oneOf")
  end

  def test_the_figures_have_every_section_and_every_field_is_required
    assert_equal SECTIONS, schemas.fetch("Analytics").fetch("properties").keys
    assert_equal %w[meta figure value total tasks], schemas.fetch("AnalyticsTaskList").fetch("properties").keys
    ([ [ "Analytics", schemas.fetch("Analytics") ] ] + analytics_components.to_a).each do |name, schema|
      next unless schema["properties"]

      assert_equal schema["properties"].keys.sort, schema.fetch("required").sort, "#{name}: a field is optional"
      assert_equal false, schema["additionalProperties"], "#{name} is not closed"
    end
  end

  def test_closed_values_are_the_registry_lists
    lists = registry.fetch("lists")
    hold_reasons = registry.fetch("hold_reasons").map { |h| h["reason"] }
    step_kinds = registry.fetch("step_kinds").map { |s| s.is_a?(Hash) ? s.fetch("kind") : s }
    {
      [ "AnalyticsTaskRow", "state" ] => lists.fetch("task_states"),
      [ "AnalyticsStepKindTime", "step_kind" ] => step_kinds,
      [ "AnalyticsStepKindTime", "step_class" ] => lists.fetch("step_classes"),
      [ "AnalyticsClassTime", "step_class" ] => lists.fetch("step_classes"),
      [ "AnalyticsWorkInProgressKind", "step_kind" ] => step_kinds,
      [ "AnalyticsOpenStep", "step_kind" ] => step_kinds,
      [ "AnalyticsHoldWait", "reason" ] => hold_reasons,
      [ "AnalyticsQuestionBasis", "basis" ] => lists.fetch("question_bases"),
      [ "AnalyticsWindowCount", "window" ] => lists.fetch("limit_windows"),
      [ "AnalyticsJobInterruption", "job_kind" ] => registry.fetch("job_kinds").map { |k| k.fetch("kind") },
      [ "AnalyticsNeedsYouKind", "kind" ] => enum_of("InboxItem", "kind"),
      [ "AnalyticsCheckResultCount", "result" ] => registry.fetch("check_results") + %w[overridden unfinished]
    }.each do |(component, name), expected|
      assert_equal expected, enum_of(component, name), "#{component}.#{name}"
    end
    assert_equal %w[building reviewing] + registry.fetch("job_kinds").map { |k| k.fetch("kind") } + %w[replying],
      enum_of("AnalyticsWorkSpend", "work")
    # A credential is named by its id and the owner's name; the provider
    # guide's provider enums stay the seven it lists.
    assert_equal %w[source credential_id name], schemas.fetch("AnalyticsCredentialRef").fetch("properties").keys
  end

  def test_the_read_returns_no_secret_prompt_note_payload_or_email
    analytics_components.each do |name, schema|
      (schema["properties"] || {}).each do |field, definition|
        refute_match FORBIDDEN, field, "#{name}.#{field}"
        types = Array(definition["type"])
        next unless types.include?("string") && !definition.key?("enum") && !definition.key?("format") &&
          !definition.key?("const")

        assert_includes FREE_TEXT, field, "#{name}.#{field} is free text the read may not return (FR-168)"
      end
    end
  end

  def test_inline_task_lists_are_bounded_and_the_drill_down_is_whole
    bounded = analytics_components.flat_map do |name, schema|
      (schema["properties"] || {}).filter_map do |field, definition|
        ref = definition.dig("items", "$ref").to_s
        "#{name}.#{field}" if ref.end_with?("AnalyticsTopTask", "AnalyticsTopCriterion", "AnalyticsOpenStep")
      end
    end
    assert_equal %w[AnalyticsCriteria.top_criteria AnalyticsSpend.top_tasks AnalyticsWorkInProgress.open_steps], bounded.sort
    bounded.each do |path|
      component, field = path.split(".")
      assert_equal 20, property(component, field).fetch("maxItems"), path
    end
    refute property("AnalyticsTaskList", "tasks").key?("maxItems"), "a drill-down lists every task of its figure"
  end

  def test_every_section_but_the_snapshot_says_where_its_data_starts
    %w[throughput time waiting criteria reviews rule_checks interruptions spend outward_actions].each do |section|
      component = schemas.fetch("Analytics").fetch("properties").fetch(section).fetch("$ref").split("/").last
      assert_equal [ "string", "null" ], property(component, "not_recorded_before").fetch("type"), component
      assert_equal "date-time", property(component, "not_recorded_before").fetch("format"), component
    end
  end
end
