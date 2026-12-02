require "test_helper"

# get_analytics over HTTP (FR-155, FR-168, FR-169): the owner's session is
# required; the query is checked as the contract says (400 malformed for a
# bad period, time zone, project id, figure or value; 404 for another
# workspace's project); every answer matches openapi.json; and a read
# changes no row of any table but the owner's session, whose last use the
# sign-in records. A snapshot cannot be opened inside a test's own
# transaction, so this is a CommittingTestCase.
class AnalyticsReadTest < CommittingTestCase
  include ActionDispatch::IntegrationTest::Behavior
  include OpenapiAssertions

  PATH = "/v1/owner/analytics".freeze
  # Rows a read may change: the session's last use (AuthenticatesOwner).
  MAY_CHANGE = %w[sessions].freeze

  setup do
    @owner_token = scenario.owner_token
    builder = scenario.seat(role: "builder")
    @project = scenario.project(name: "Website")
    @task = scenario.task(state: "done", builder: builder, project: @project)
  end

  def analytics(query = nil, token: @owner_token, **params)
    get PATH, params: query || params, headers: ({ "Authorization" => "Bearer #{token}" } if token).to_h
  end

  def assert_refused(status, code, query)
    analytics(query)
    assert_response status, "#{query.inspect}: #{response.body}"
    assert_equal code, response.parsed_body.dig("error", "code"), query.inspect
    assert_response_matches_contract
  end

  # A digest of every row of every table, but those a read may change.
  def tables_digest
    connection = ActiveRecord::Base.lease_connection
    tables = connection.tables - MAY_CHANGE - %w[schema_migrations ar_internal_metadata]
    tables.sort.to_h do |table|
      quoted = connection.quote_table_name(table)
      [ table, connection.select_value("SELECT md5(COALESCE(string_agg(t::text, '|' ORDER BY t::text), '')) FROM #{quoted} t") ]
    end
  end

  test "it is 401 without the owner's session" do
    seat = scenario.seat
    [ nil, scenario.token_for(seat), scenario.helper_token ].each do |token|
      analytics({ period: "today", time_zone: "UTC" }, token: token)
      assert_response :unauthorized
      assert_equal "unauthenticated", response.parsed_body.dig("error", "code")
    end
  end

  test "it answers the figures and each drill-down, matching the contract" do
    analytics(period: "last_7_days", time_zone: "America/Los_Angeles")
    assert_response :ok, response.body
    assert_response_matches_contract
    assert_equal 1, response.parsed_body.dig("throughput", "done")
    assert_equal "all", response.parsed_body.dig("meta", "project_scope")

    analytics(period: "all_time", time_zone: "Europe/Berlin", project_id: @project.id)
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ "one", @project.id ], response.parsed_body.fetch("meta").values_at("project_scope", "project_id")

    analytics(period: "today", time_zone: "UTC", project_id: "none", figure: "done")
    assert_response :ok
    assert_response_matches_contract
    assert_equal 0, response.parsed_body.fetch("total")

    analytics(period: "today", time_zone: "Asia/Kolkata", figure: "done")
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ @task.id ], response.parsed_body.fetch("tasks").map { |row| row.dig("task", "task_id") }
  end

  test "a bad period, time zone, project id, figure or value is 400 malformed" do
    good = { period: "today", time_zone: "UTC" }
    [
      {}, { time_zone: "UTC" }, { period: "today" }, good.merge(period: "yesterday"),
      good.merge(time_zone: "Mars/Olympus"), good.merge(time_zone: "+05:00"), good.merge(time_zone: "x" * 65),
      good.merge(project_id: "not-a-uuid"), good.merge(figure: "everything"), good.merge(value: "owner"),
      good.merge(figure: "done", value: "x"), good.merge(figure: "step_kind"), good.merge(figure: "step_kind", value: "nap"),
      good.merge(figure: "done_in_rounds", value: "0"), good.merge(figure: "done_in_rounds", value: "-1"),
      good.merge(figure: "added", value: "robot"), good.merge(figure: "failed_reviews", value: "rules")
    ].each { |query| assert_refused(400, "malformed", query) }
  end

  test "another workspace's project, or one that does not exist, is 404 not_found" do
    other = Scenario.new.project
    [ other.id, SecureRandom.uuid ].each do |id|
      assert_refused(404, "not_found", period: "today", time_zone: "UTC", project_id: id)
    end
  end

  test "reading writes no event, no command row and no step, and changes no table but the session" do
    analytics(period: "today", time_zone: "UTC") # the session's first use is recorded
    before = tables_digest
    seq = Workspace.find(scenario.workspace_id).last_seq

    analytics(period: "all_time", time_zone: "America/Los_Angeles")
    assert_response :ok
    analytics(period: "last_30_days", time_zone: "UTC", figure: "work_in_progress")
    assert_response :ok
    analytics(period: "today", time_zone: "UTC", figure: "bad")
    assert_response :bad_request

    assert_equal before, tables_digest
    assert_equal seq, Workspace.find(scenario.workspace_id).last_seq
  end
end
