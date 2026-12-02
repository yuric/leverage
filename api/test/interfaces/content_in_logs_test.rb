require "test_helper"

# Task text, a rule's name and instruction, a checker's reason, an override
# reason, notes and evidence are content (PRD, Privacy: event payloads hold
# no content; content lives in its own tables). The server's log is not one
# of them: the request log's "Parameters:" line keeps each parameter's key,
# and its value only when the value is an id (milestone 4 plan RT-8, whose
# end-to-end scan looks for a test's marker words in every log line).
class ContentInLogsTest < ActionDispatch::IntegrationTest
  MARKER = "zqmarker#{SecureRandom.hex(4)}".freeze
  ID = "00000000-0000-4000-8000-0000000000e1".freeze

  def filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)

  def schemas = Leverage::Contract.openapi.dig("components", "schemas")

  # Probe one string at a time: alternative shapes may use the same field
  # for different objects. Include every optional property as well as every
  # alternative, and keep the surrounding objects and arrays the filter sees.
  def text_probes(schema, &block)
    if (ref = schema["$ref"])
      target = ref.delete_prefix("#/").split("/").reduce(Leverage::Contract.openapi) do |node, key|
        node.fetch(key.gsub("~1", "/").gsub("~0", "~"))
      end
      text_probes(target, &block)
    end
    yield(schema["format"] == "uuid" ? ID : MARKER) if Array(schema["type"]).include?("string")
    schema.fetch("properties", {}).each do |name, property|
      text_probes(property) { |value| yield({ name => value }) }
    end
    text_probes(schema["items"]) { |value| yield([ value ]) } if schema["items"]
    %w[oneOf anyOf allOf].each do |keyword|
      schema.fetch(keyword, []).each { |alternative| text_probes(alternative, &block) }
    end
  end

  def request_schemas
    Leverage::Contract.openapi["paths"].flat_map do |path, methods|
      methods.filter_map do |verb, operation|
        schema = operation.is_a?(Hash) && operation.dig("requestBody", "content", "application/json", "schema")
        [ "#{verb.upcase} #{path}", schema ] if schema
      end
    end
  end

  test "no request body's text reaches the log; its ids do" do
    cases = request_schemas
    assert_operator cases.size, :>=, 40
    cases.each do |name, schema|
      text_probes(schema) do |body|
        filtered = JSON.generate(filter.filter(body.merge("id" => ID)))
        assert_not_includes filtered, MARKER, name
        assert_includes filtered, ID, "#{name}: an id stays"
      end
    end
  end

  test "the probes cover optional nested fields, referenced properties and every mention target" do
    agent = text_probes_for("GrantAccessRequest")
    assert_includes agent, { "note" => MARKER }
    assert_includes agent, { "binding" => { "shown_values" => { "agent" => { "provider" => MARKER } } } }
    targets = text_probes_for("MentionReplyRequest")
    assert_includes targets, { "mentions" => [ { "alias" => MARKER } ] }
    assert_includes targets, { "mentions" => [ { "seat_id" => ID } ] }
    assert_includes text_probes_for("LimitReport"), { "tool_version" => MARKER }
  end

  def text_probes_for(component) = enum_for(:text_probes, schemas.fetch(component)).to_a

  test "a menu search is content even when its query looks like a UUID" do
    [ MARKER, ID ].each do |query|
      request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/v1/owner/search?q=#{query}"))
      request.set_header("action_dispatch.parameter_filter", Rails.application.config.filter_parameters)
      assert_equal "/v1/owner/search?q=[FILTERED]", request.filtered_path
      assert_equal({ "q" => "[FILTERED]" }, request.filtered_parameters)
    end
  end

  test "comment text that looks like an ID is still filtered" do
    assert_equal({ "id" => ID, "text" => "[FILTERED]" }, filter.filter({ "id" => ID, "text" => ID }))
  end

  test "the request log of a task's add and its contract holds none of its text" do
    scenario = Scenario.new
    headers = { "Authorization" => "Bearer #{scenario.owner_token}", "Content-Type" => "application/json" }
    io = StringIO.new
    capture = ActiveSupport::Logger.new(io)
    Rails.logger.broadcast_to(capture)
    begin
      post "/v1/owner/tasks", params: { title: "Title #{MARKER}", details: "Goal #{MARKER}" }.to_json,
        headers: headers.merge("Idempotency-Key" => "key-#{SecureRandom.hex(6)}")
      assert_response :success
      task = response.parsed_body.dig("result", "task_id")
      contract = { title: "Title #{MARKER}", details: "Goal #{MARKER}\n\nDetails #{MARKER}",
                   criteria: [ { text: "Criterion #{MARKER}", kind: "build" },
                               { text: "An independent reviewer agrees.", kind: "review" } ], actions: [],
                   minimum_strength_rank: nil, budget_cap: nil, work_reference: nil }
      post "/v1/owner/tasks/#{task}/complete-contract", params: contract.to_json,
        headers: headers.merge("Idempotency-Key" => "key-#{SecureRandom.hex(6)}")
      assert_response :success
    ensure
      Rails.logger.stop_broadcasting_to(capture)
    end
    log = io.string
    assert_match(/leverage\.command command=complete_contract /, log, "the log was captured")
    assert_match(/Parameters: .*"details" => "\[FILTERED\]"/, log)
    assert_includes log, task, "the task's id is kept"
    assert_not_includes log, MARKER
  end
end
