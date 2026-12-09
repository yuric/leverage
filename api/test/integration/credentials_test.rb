require "test_helper"
require_relative "../support/http_calls"

class CredentialsTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner_token
  end

  test "an empty order completes only when the added set is empty" do
    key = new_key("empty-order")
    call("reorder_credentials", token: @owner, key: key, body: { "order" => [] }, check_request: false)
    assert_response :ok
    assert_response_matches_contract
    assert_equal "completed", response.parsed_body.fetch("outcome")
    assert_empty events(key)

    @scenario.credential
    key = new_key("incomplete-order")
    call("reorder_credentials", token: @owner, key: key, body: { "order" => [] }, check_request: false)
    assert_response :unprocessable_content
    assert_response_matches_contract
    assert_equal "invalid", response.parsed_body.dig("error", "code")
    assert_empty events(key)
    refute Command.exists?(workspace_id: @scenario.workspace_id, key: key)
  end

  test "an observation too far ahead is invalid and the owner sees the subsequent valid reading" do
    helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
    id = @scenario.credential.id
    now = @scenario.database_now.round(6)
    call("report_reading", token: helper, ids: id_path(id), key: new_key("ahead"),
      body: reading(id, observed_at: now + 2.minutes, percent_used: 99))
    assert_response :unprocessable_content
    assert_response_matches_contract
    assert_equal "invalid", response.parsed_body.dig("error", "code")

    valid = reading(id, observed_at: now, percent_used: 25)
    complete("report_reading", token: helper, ids: id_path(id), body: valid)
    assert_equal valid, list_credentials.sole.fetch("reading")
    assert_equal 1, CredentialReading.where(credential_id: id).count
  end

  test "installer execution and version failures round-trip without provider text" do
    @helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
    [ nil, "no_answer" ].each do |failure|
      id = complete("install_tool", ids: { "provider" => "codex" },
        body: { "confirmed" => true }).fetch("helper_request_id")
      assert_equal id, pickup("install_tool").fetch("id")
      result = { "outcome" => "failed", "tool_version" => nil, "plan" => nil, "account_email" => nil,
                 "checks" => [ { "check" => "tool_installed", "passed" => false, "failure" => failure } ] }
      key = new_key("installer-execution-failed")
      complete("report_request_result", token: @helper, ids: id_path(id), key: key, body: { "result" => result })
      call("get_helper_request", token: @owner, ids: id_path(id))
      assert_response :ok
      assert_response_matches_contract
      request = response.parsed_body.fetch("request")
      assert_equal "failed", request.fetch("state")
      assert_equal result, request.fetch("result")
      assert_empty events(key)
    end
  end

  test "install status reads without waiting and Retry recovers the same request or a stale pickup" do
    @helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
    route = { "provider" => "codex" }
    id = complete("install_tool", ids: route, body: { "confirmed" => true }).fetch("helper_request_id")
    assert_equal id, pickup("install_tool").fetch("id")
    status = lambda do
      call("get_helper_request", token: @owner, ids: id_path(id), query: { "wait" => 0 })
      assert_response :ok
      assert_response_matches_contract
      response.parsed_body.fetch("request")
    end
    assert_equal "picked_up", status.call.fetch("state")
    retry_body = { "confirmed" => true, "previous_request_id" => id }
    assert_equal id, complete("install_tool", ids: route, body: retry_body).fetch("helper_request_id")
    call("install_tool", token: @owner, ids: { "provider" => "claude" }, key: new_key, body: retry_body)
    assert_response :not_found
    assert_response_matches_contract

    picked_up = 16.minutes.ago
    HelperRequest.find(id).update!(requested_at: picked_up, picked_up_at: picked_up)
    replacement = complete("install_tool", ids: route, body: retry_body).fetch("helper_request_id")
    refute_equal id, replacement
    assert_equal "failed", status.call.fetch("state")
    assert_empty status.call.fetch("result").fetch("checks")
    assert_equal id, complete("install_tool", ids: route, body: retry_body).fetch("helper_request_id")
    assert_equal replacement, pickup("install_tool").fetch("id")
  end

  test "restarting the helper ends both queued and picked-up installs without waiting for recovery" do
    @helper = complete("issue_helper_token", body: { "name" => "First helper" }).fetch("helper_token")
    previous = %w[codex claude].to_h do |provider|
      id = complete("install_tool", ids: { "provider" => provider }, body: { "confirmed" => true }).fetch("helper_request_id")
      [ provider, id ]
    end
    assert_equal previous["codex"], pickup("install_tool").fetch("id")
    @helper = complete("issue_helper_token", body: { "name" => "Restarted helper" }).fetch("helper_token")
    previous.each do |provider, id|
      call("get_helper_request", token: @owner, ids: id_path(id), query: { "wait" => 0 })
      assert_response :ok
      assert_response_matches_contract
      assert_equal "failed", response.parsed_body.dig("request", "state")
      replacement = complete("install_tool", ids: { "provider" => provider }, body: { "confirmed" => true }).fetch("helper_request_id")
      refute_equal id, replacement
      assert_equal replacement, pickup("install_tool").fetch("id")
    end
  end

  test "credential changes go through all three interfaces and the log replays and passes its audit" do
    @helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
    spare = add_account("Spare login", "claude")
    token = add_account("Sample API account", "openai_api", kind: "api_token")
    login = add_account("Main login", "claude")
    assert_equal [ spare, login, token ], list_credentials.map { |row| row.dig("credential", "id") }
    assert_equal [ spare, login, token ], list_credentials.map { |row| row.dig("reading", "credential_id") }

    verify_all([ spare, login, token ])
    seat, seat_token = connect_builder(login)
    task = claim_task(seat_token, login, "Read to continue")
    wait_on_limit(seat, task, login)
    key = new_key("capacity")
    complete("report_reading", token: @helper, ids: id_path(login), key: key,
      body: reading(login, observed_at: Credential.find(login).limited_since + Rational(1, 1_000_000), percent_used: 40))
    assert_equal %w[hold.closed inbox.resolved], events(key).map(&:type)
    assert events(key).all? { |event| event.actor_id == Helper.find_by!(workspace_id: @scenario.workspace_id).id }
    assert_nil Credential.find(login).limited_since
    seat_token = start_run(login)
    complete("cancel_task", ids: id_path(task))

    task = claim_task(seat_token, login, "Reorder to continue")
    wait_on_limit(seat, task, login)
    key = new_key("reorder")
    complete("reorder_credentials", key: key, body: { "order" => [ login, spare, token ] })
    assert_equal %w[credential.order_changed credential.order_changed hold.closed credential.switched inbox.resolved],
      events(key).map(&:type)
    assert_equal spare, Task.find(task).credential_id
    start_run(spare)

    key = new_key("rename")
    complete("rename_credential", ids: id_path(token), key: key, body: { "name" => "Renamed sample account" })
    assert_equal [ "credential.renamed", {} ], events(key).sole.then { |event| [ event.type, event.payload ] }
    assert_equal "Renamed sample account", list_credentials.last.dig("credential", "name")

    key = new_key("in-use")
    call("remove_credential", token: @owner, key: key, ids: id_path(login))
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "credential_in_use", response.parsed_body.dig("refusal", "code")
    assert_empty events(key)
    assert Credential.exists?(login)

    refresh = complete("refresh_usage").fetch("helper_request_ids")
    requests = pick_up_batch("read_usage", refresh, [ login, spare, token ])
    [ login, spare ].each { |id| finish(requests.fetch(id), %w[reading_taken]) }
    key = new_key("remove")
    complete("remove_credential", ids: id_path(token), key: key)
    assert_equal [ "credential.removed" ], events(key).map(&:type)
    assert_late_result(requests.fetch(token))
    assert_equal [ login, spare ], list_credentials.map { |row| row.dig("credential", "id") }
    refute CredentialReading.exists?(credential_id: token)

    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id)
  end

  test "interrupted login recovery replays only a verified login and leaves the original name available" do
    @helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
    old = SecureRandom.uuid
    body = { "credential_id" => old, "kind" => "login", "provider" => "gemini", "name" => "Example",
             "masked_label" => nil, "model" => nil, "effort" => nil, "strength_rank" => nil }
    first = complete("add_credential", body: body)
    older_request = pickup("run_add_checks", old)
    assert_equal first, complete("add_credential", body: body.merge("credential_id" => SecureRandom.uuid, "name" => " Example "))
    assert_empty list_credentials
    assert_equal old, response.parsed_body.fetch("pending_logins").sole.fetch("id")
    complete("rename_credential", ids: id_path(old), body: { "pending_login" => true, "name" => "Corrected" })
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)

    replacement = SecureRandom.uuid
    complete("add_credential", body: body.merge("credential_id" => replacement, "name" => "Corrected", "retry_login_id" => old))
    request = pickup("run_add_checks", replacement)
    finish(older_request, add_checks("login"))
    assert_empty list_credentials
    complete("remove_credential", ids: id_path(replacement), body: { "pending_login" => true })
    call("list_helper_credentials", token: @helper)
    assert_response :ok
    assert_response_matches_contract
    assert_equal [ old, replacement ].sort, response.parsed_body.fetch("discarded_login_ids")
    finish(request, add_checks("login"))
    assert_empty list_credentials
    assert_empty response.parsed_body.fetch("pending_logins")
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)

    verified = add_account("Example", "gemini")
    assert_equal verified, list_credentials.sole.dig("credential", "id")
    assert_equal 1, Event.where(workspace_id: @scenario.workspace_id, type: "credential.added").count
    assert_empty Leverage::Replay.diff(@scenario.workspace_id)
    assert_empty Leverage::LogAudit.call(@scenario.workspace_id)
  end

  test "same-name Add Retry during install keeps one provider installation" do
    @helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
    old = SecureRandom.uuid
    body = { "credential_id" => old, "kind" => "login", "provider" => "codex", "name" => "Example",
             "masked_label" => nil, "model" => nil, "effort" => nil, "strength_rank" => nil }
    complete("add_credential", body: body)
    pickup("run_add_checks", old)
    route = { "provider" => "codex" }
    installer = complete("install_tool", ids: route, body: { "confirmed" => true }).fetch("helper_request_id")
    assert_equal installer, pickup("install_tool").fetch("id")
    replacement = SecureRandom.uuid
    complete("add_credential", body: body.merge("credential_id" => replacement, "retry_login_id" => old))
    assert_equal installer, complete("install_tool", ids: route, body: { "confirmed" => true }).fetch("helper_request_id")
    assert_equal installer, complete("install_tool", ids: route, body: { "confirmed" => true, "previous_request_id" => installer }).fetch("helper_request_id")
    assert_equal 1, HelperRequest.where(workspace_id: @scenario.workspace_id, kind: "install_tool").count
    assert_equal replacement, complete("add_credential", body: body.merge("credential_id" => SecureRandom.uuid)).fetch("credential_id")
  end

  test "post-sign-in failure details round-trip through progress and result while passed or overlong details are invalid" do
    @helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
    credential_id = SecureRandom.uuid
    body = { "credential_id" => credential_id, "kind" => "login", "provider" => "codex", "name" => "Detail check",
             "masked_label" => nil, "model" => nil, "effort" => nil, "strength_rank" => nil }
    complete("add_credential", body: body)
    request_id = pickup("run_add_checks", credential_id).fetch("id")

    call("report_request_progress", token: @helper, ids: id_path(request_id), key: new_key("non-failed-detail"),
      body: { "check" => "test_prompt", "state" => "running", "failure" => nil, "install" => nil, "detail" => "too early" })
    assert_response :unprocessable_content
    assert_response_matches_contract
    assert_equal "invalid", response.parsed_body.dig("error", "code")

    call("report_request_progress", token: @helper, ids: id_path(request_id), key: new_key("pre-signin-progress-detail"),
      body: { "check" => "signed_in", "state" => "failed", "failure" => "not_signed_in", "install" => nil,
              "detail" => "must reject" })
    assert_response :unprocessable_content
    assert_response_matches_contract
    assert_equal "invalid", response.parsed_body.dig("error", "code")

    call("report_request_progress", token: @helper, ids: id_path(request_id), key: new_key("overlong-detail"),
      body: { "check" => "test_prompt", "state" => "failed", "failure" => "no_answer", "install" => nil,
              "detail" => "x" * 1001 }, check_request: false)
    assert_response :unprocessable_content
    assert_response_matches_contract
    assert_equal "invalid", response.parsed_body.dig("error", "code")

    detail = "Usage limit reached for gpt-5"
    progress_entry = { "check" => "test_prompt", "state" => "failed", "failure" => "no_answer", "install" => nil,
                       "detail" => detail }
    complete("report_request_progress", token: @helper, ids: id_path(request_id), key: new_key("detail-progress"),
      body: progress_entry)

    passed_with_detail = {
      "outcome" => "failed", "tool_version" => nil, "plan" => nil, "account_email" => nil,
      "checks" => [ { "check" => "test_prompt", "passed" => true, "failure" => nil, "detail" => "unexpected" } ]
    }
    call("report_request_result", token: @helper, ids: id_path(request_id), key: new_key("passed-detail"),
      body: { "result" => passed_with_detail })
    assert_response :unprocessable_content
    assert_response_matches_contract
    assert_equal "invalid", response.parsed_body.dig("error", "code")

    signed_in_with_detail = {
      "outcome" => "failed", "tool_version" => nil, "plan" => nil, "account_email" => nil,
      "checks" => [ { "check" => "signed_in", "passed" => false, "failure" => "not_signed_in", "detail" => "must reject" } ]
    }
    call("report_request_result", token: @helper, ids: id_path(request_id), key: new_key("pre-signin-result-detail"),
      body: { "result" => signed_in_with_detail })
    assert_response :unprocessable_content
    assert_response_matches_contract
    assert_equal "invalid", response.parsed_body.dig("error", "code")

    result = {
      "outcome" => "failed", "tool_version" => "0.169.0", "plan" => nil, "account_email" => nil,
      "checks" => [
        { "check" => "tool_installed", "passed" => true, "failure" => nil },
        { "check" => "signed_in", "passed" => true, "failure" => nil },
        { "check" => "test_prompt", "passed" => false, "failure" => "no_answer", "detail" => detail }
      ]
    }
    complete("report_request_result", token: @helper, ids: id_path(request_id), key: new_key("detail-result"),
      body: { "result" => result })

    call("get_helper_request", token: @owner, ids: id_path(request_id))
    assert_response :ok
    assert_response_matches_contract
    fetched = response.parsed_body.fetch("request")
    assert_equal [ progress_entry ], fetched.fetch("progress")
    assert_equal result, fetched.fetch("result")
  end

  private

  def id_path(id) = { "id" => id }

  def complete(operation, token: @owner, ids: {}, key: new_key(operation), body: nil)
    call(operation, token: token, key: key, ids: ids, body: body)
    assert_response :ok, operation
    assert_response_matches_contract
    assert_equal "completed", response.parsed_body.fetch("outcome"), operation
    response.parsed_body["result"]
  end

  def events(key) = Event.where(workspace_id: @scenario.workspace_id, command_id: key).order(:seq).to_a

  def list_credentials
    call("list_credentials", token: @owner)
    assert_response :ok
    assert_response_matches_contract
    response.parsed_body.fetch("credentials")
  end

  def pickup(kind, credential_id = nil)
    call("get_helper_next", token: @helper, query: { "wait" => 0 })
    assert_response :ok
    assert_response_matches_contract
    request = response.parsed_body.fetch("request")
    assert request, "the helper receives #{kind}"
    assert_equal kind, request.fetch("kind")
    assert_equal credential_id, request.fetch("credential_id") if credential_id
    request
  end

  def pick_up_batch(kind, request_ids, credential_ids)
    requests = Array.new(credential_ids.size) { pickup(kind) }.index_by { |request| request.fetch("credential_id") }
    assert_equal request_ids, credential_ids.map { |id| requests.fetch(id).fetch("id") }
    requests
  end

  def finish(request, checks, key: new_key("result"))
    complete("report_request_result", token: @helper, ids: id_path(request.fetch("id")), key: key,
      body: { "result" => { "outcome" => "finished", "tool_version" => nil, "plan" => nil, "account_email" => nil,
                           "checks" => checks.map { |check| { "check" => check, "passed" => true, "failure" => nil } } } })
  end

  def add_account(name, provider, kind: "login")
    id = SecureRandom.uuid
    mask = "••••••••" if kind == "api_token"
    result = complete("add_credential", body: { "credential_id" => id, "kind" => kind, "provider" => provider,
      "name" => name, "masked_label" => mask, "model" => nil, "effort" => nil, "strength_rank" => nil })
    request = pickup("run_add_checks", id)
    assert_equal result.fetch("helper_request_id"), request.fetch("id")
    finish(request, add_checks(kind))
    first_read = pickup("read_usage", id)
    complete("report_reading", token: @helper, ids: id_path(id), body: reading(id))
    finish(first_read, %w[reading_taken])
    id
  end

  def add_checks(kind) = kind == "login" ? %w[tool_installed signed_in test_prompt] : %w[token_works]

  def verify_all(ids)
    requested = complete("verify_all_credentials").fetch("helper_request_ids")
    pick_up_batch("verify", requested, ids).each_value do |request|
      finish(request, add_checks(request.fetch("params").fetch("credential_kind")))
    end
  end

  def reading(id, observed_at: @scenario.database_now, percent_used: nil)
    figures = if percent_used
      [ { "label" => "5-hour session", "kind" => "limit", "window" => "five_hour",
          "percent_used" => percent_used, "reset_at" => nil, "value" => nil } ]
    else
      []
    end
    { "credential_id" => id, "observed_at" => observed_at.utc.iso8601(6), "state" => "ok",
      "figures" => figures, "resets" => nil, "tool_version" => nil }
  end

  def connect_builder(login)
    seat = complete("connect_seat", body: { "name" => "Made-up builder", "role" => "builder", "provider" => nil,
      "model" => nil, "effort" => nil, "strength_rank" => nil, "credential_id" => login }).fetch("seat_id")
    [ seat, start_run(login) ]
  end

  def start_run(credential_id)
    request = pickup("start_seat", credential_id)
    seat_token = complete("issue_seat_token", token: @helper, ids: id_path(request.fetch("id"))).fetch("seat_token")
    complete("report_run_started", token: @helper, ids: id_path(request.fetch("seat_id")),
      body: { "credential_id" => credential_id, "observed_at" => @scenario.database_now.utc.iso8601(6),
              "tool_version" => "9.9.9-made-up" })
    finish(request, [])
    seat_token
  end

  def claim_task(seat_token, login, title)
    task = complete("add_task", body: { "title" => title, "details" => "Made-up goal.", "priority" => "normal",
      "work_reference" => "~/work/made-up", "state" => "backlog" }).fetch("task_id")
    complete("complete_contract", ids: id_path(task), body: { "title" => title, "details" => "Made-up goal.\n\nBuild a sample.",
      "criteria" => [ { "text" => "Build the sample.", "kind" => "build" }, { "text" => "Review it.", "kind" => "review" } ],
      "actions" => [], "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => "~/work/made-up" })
    claimed = complete("claim_next_task", token: seat_token)
    assert_equal login, claimed.fetch("credential_id")
    assert_equal task, claimed.dig("task", "id")
    task
  end

  def wait_on_limit(seat, task, login)
    key = new_key("limit")
    complete("report_limit", token: @helper, key: key, ids: id_path(login),
      body: { "credential_id" => login, "seat_id" => seat, "task_id" => task, "review_id" => nil, "job_id" => nil,
              "window" => "five_hour", "reset_at" => nil, "observed_at" => @scenario.database_now.utc.iso8601(6),
              "tool_version" => "9.9.9-made-up" })
    assert_equal %w[credential.limit_reached hold.opened inbox.opened], events(key).map(&:type)
  end

  def assert_late_result(request)
    row = HelperRequest.find(request.fetch("id"))
    assert_equal "failed", row.state
    assert_nil row.result
    before = row.attributes
    key = new_key("late-result")
    finish(request, %w[reading_taken], key: key)
    assert_empty events(key)
    assert_equal before, row.reload.attributes
  end
end
