require "test_helper"
require_relative "../support/http_calls"

# Run transcripts (PRD FR-199 to FR-204) through the three interfaces: the
# helper starts the seat's runs and reports their limits and sign-outs, the
# holder's runner records each run's transcript, and the builder's briefing
# and the owner's task page list the same recorded runs. Reading a former
# run's transcript asks no provider and no helper: it is Leverage's copy.
class RunTranscriptsTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  setup do
    @scenario = Scenario.new
    @owner = @scenario.owner_token
    @helper = complete("issue_helper_token", body: { "name" => "Made-up helper" }).fetch("helper_token")
  end

  test "a limit mid-run hands over to another provider, and the next run lists and reads the interrupted one" do
    login = add_account("Main login", "claude")
    other = add_account("Other provider", "codex")
    seat, first_token = connect_builder(login)
    task = claim_task(first_token, login, "Continue after a limit")
    first = runs(first_token, task).sole
    assert_equal [ 1, login, "claude", "recording", nil ], first.values_at("position", "credential_id", "provider",
      "transcript_state", "interruption")
    assert_empty briefing(first_token, task).fetch("previous_runs"), "the first run has no earlier run"

    recorded = record(first_token, task, entries(%w[prompt agent tool_call tool_result]), thread: "made-up-thread-1")
    assert_equal [ 4, "made-up-thread-1" ], recorded.values_at("entry_count", "provider_thread_id")

    key = report("report_limit", login, seat, task)
    limit = events(key).find { |event| event.type == "credential.limit_reached" }
    assert_equal %w[credential.limit_reached credential.switched], events(key).map(&:type)
    second_token = start_run(other)

    listed = runs(second_token, task)
    assert_equal [ 1, 2 ], listed.pluck("position")
    assert_equal [ "limit", limit.id ], listed.first.values_at("interruption", "interruption_event_id")
    refute_nil listed.first.fetch("ended_at")
    assert_equal [ other, "codex", "recording", nil ], listed.last.values_at("credential_id", "provider",
      "transcript_state", "interruption")
    assert_equal [ listed.first ], briefing(second_token, task).fetch("previous_runs")
    path = "/v1/tasks/#{task}/runs/#{listed.first.fetch("id")}/transcript"
    assert_equal path, listed.first.fetch("transcript_path")

    requests = HelperRequest.where(workspace_id: @scenario.workspace_id).count
    read = transcript(second_token, task, listed.first.fetch("id"))
    assert_equal %w[prompt agent tool_call tool_result], read.fetch("entries").pluck("kind")
    assert_equal "Made-up tool_result text 3.", read.fetch("entries").last.fetch("text")
    assert_equal listed.first, read.fetch("run")
    assert_equal requests, HelperRequest.where(workspace_id: @scenario.workspace_id).count, "reading asks the helper nothing"

    page = task_page(task)
    assert_equal listed.map { |run| run.merge("transcript_path" => run.fetch("transcript_path").sub("/v1/tasks", "/v1/owner/tasks")) },
      page.fetch("runs")
    owner_read = owner_transcript(task, listed.first.fetch("id"))
    assert_equal read.fetch("entries"), owner_read.fetch("entries")
    assert_equal page.fetch("runs").first, owner_read.fetch("run")

    call("get_task_runs", token: first_token, ids: { "id" => task })
    assert_response :unauthorized, "the interrupted run's token has ended"
    assert_empty Leverage::Replay.diff(@scenario.workspace_id), "runs and transcripts are outside the log"
  end

  test "a sign-out with one eligible account of another provider hands over and keeps the interrupted transcript" do
    login = add_account("Main login", "claude")
    other = add_account("Other provider", "gemini")
    seat, first_token = connect_builder(login)
    task = claim_task(first_token, login, "Continue after a sign-out")
    record(first_token, task, entries(%w[prompt tool_call tool_result note]))

    key = report("report_signed_out", login, seat, task)
    signed_out = events(key).find { |event| event.type == "credential.signed_out" }
    assert_equal %w[credential.signed_out credential.switched], events(key).map(&:type)
    second_token = start_run(other)

    previous = briefing(second_token, task).fetch("previous_runs").sole
    assert_equal [ 1, "signed_out", signed_out.id, login, 4 ],
      previous.values_at("position", "interruption", "interruption_event_id", "credential_id", "entry_count")
    assert_equal %w[prompt tool_call tool_result note],
      transcript(second_token, task, previous.fetch("id")).fetch("entries").pluck("kind")
    assert_equal [ 1, 2 ], task_page(task).fetch("runs").pluck("position")
    assert_equal [ other, "gemini" ], runs(second_token, task).last.values_at("credential_id", "provider")
  end

  test "with no eligible backup the task waits under a credential hold, its run listed, and the run after the hold lists it" do
    login = add_account("Main login", "claude")
    seat, first_token = connect_builder(login)
    task = claim_task(first_token, login, "Wait for the reset")
    record(first_token, task, entries(%w[prompt agent tool_result]))
    key = report("report_limit", login, seat, task, reset_at: nil)
    assert_equal %w[credential.limit_reached hold.opened inbox.opened], events(key).map(&:type)

    page = task_page(task)
    assert_equal "working", page.dig("task", "state")
    assert(page.fetch("holds").any? { |hold| hold.fetch("reason") == "credential_limit" && hold.fetch("closed_at").nil? })
    held = page.fetch("runs").sole
    assert_equal [ "limit", 3, "recording" ], held.values_at("interruption", "entry_count", "transcript_state")
    assert_equal "/v1/owner/tasks/#{task}/runs/#{held.fetch("id")}/transcript", held.fetch("transcript_path")
    assert_equal 3, owner_transcript(task, held.fetch("id")).fetch("entries").size

    key = new_key("capacity")
    complete("report_reading", token: @helper, ids: id_path(login), key: key,
      body: reading(login, observed_at: Credential.find(login).limited_since + Rational(1, 1_000_000), percent_used: 40))
    assert_includes events(key).map(&:type), "hold.closed"
    second_token = start_run(login)

    previous = briefing(second_token, task).fetch("previous_runs")
    assert_equal [ held.fetch("id") ], previous.pluck("id")
    assert_equal [ 1, 2 ], runs(second_token, task).pluck("position")
    assert_equal [ login, login ], runs(second_token, task).pluck("credential_id")
  end

  test "three runs across repeated handoffs keep their order" do
    first_login = add_account("Main login", "claude")
    second_login = add_account("Second", "codex")
    third_login = add_account("Third", "gemini")
    seat, token = connect_builder(first_login)
    task = claim_task(token, first_login, "Hand over twice")
    report("report_limit", first_login, seat, task)
    token = start_run(second_login)
    record(token, task, entries(%w[prompt]))
    report("report_limit", second_login, seat, task)
    token = start_run(third_login)

    listed = runs(token, task)
    assert_equal [ 1, 2, 3 ], listed.pluck("position")
    assert_equal [ first_login, second_login, third_login ], listed.pluck("credential_id")
    assert_equal [ "limit", "limit", nil ], listed.pluck("interruption")
    assert_equal [ [ "unavailable", "not_recorded" ], [ "recording", nil ], [ "recording", nil ] ],
      listed.map { |run| run.values_at("transcript_state", "unavailable_reason") }
    assert_equal listed.first(2), briefing(token, task).fetch("previous_runs")
    assert_equal listed.map { |run| run.fetch("id") }, task_page(task).fetch("runs").pluck("id")
  end

  test "a seat whose same run claims the task again after another seat starts a new run" do
    first_login = add_account("Main login", "claude")
    second_login = add_account("Second", "codex")
    first_seat, first_token = connect_builder(first_login)
    task = claim_task(first_token, first_login, "Claimed again")
    complete("release_task", token: first_token, ids: id_path(task), body: { "reason" => "unable_to_continue" })
    second_seat, second_token = connect_builder(second_login)
    assert_equal task, complete("claim_next_task", token: second_token).dig("task", "id")
    record(second_token, task, entries(%w[prompt]))
    complete("release_task", token: second_token, ids: id_path(task), body: { "reason" => "unable_to_continue" })
    assert_equal task, complete("claim_next_task", token: first_token).dig("task", "id")

    listed = runs(first_token, task)
    assert_equal [ 1, 2, 3 ], listed.pluck("position")
    assert_equal [ first_seat, second_seat, first_seat ], listed.pluck("seat_id")
    assert_equal [ 1, 2 ], briefing(first_token, task).fetch("previous_runs").pluck("position")
    assert_equal 3, record(first_token, task, entries(%w[prompt])).fetch("position")
    assert_equal listed.pluck("id"), task_page(task).fetch("runs").pluck("id")
  end

  test "the same seat releasing and claiming the task again with no run between starts a new run that keeps both transcripts" do
    login = add_account("Main login", "claude")
    seat, token = connect_builder(login)
    task = claim_task(token, login, "Claimed back")
    first = record(token, task, entries(%w[prompt agent]))
    complete("release_task", token: token, ids: id_path(task), body: { "reason" => "unable_to_continue" })
    assert_equal task, complete("claim_next_task", token: token).dig("task", "id")
    second = record(token, task, entries(%w[prompt agent]).map { |entry| entry.merge("text" => "Second try #{entry.fetch("position")}.") })

    refute_equal first.fetch("id"), second.fetch("id")
    listed = runs(token, task)
    assert_equal [ [ 1, seat, "complete" ], [ 2, seat, "recording" ] ],
      listed.map { |run| run.values_at("position", "seat_id", "transcript_state") }
    assert listed.first.fetch("ended_at"), "the released run ended"
    assert_equal [ "Made-up prompt text 0.", "Made-up agent text 1." ],
      transcript(token, task, first.fetch("id")).fetch("entries").pluck("text")
    assert_equal [ "Second try 0.", "Second try 1." ], transcript(token, task, second.fetch("id")).fetch("entries").pluck("text")
    assert_equal [ 1 ], briefing(token, task).fetch("previous_runs").pluck("position")
  end

  test "a submit ends the run with its transcript complete, and a cancel mid-run ends it truncated" do
    login = add_account("Main login", "claude")
    _seat, token = connect_builder(login)
    task = claim_task(token, login, "Submitted")
    record(token, task, entries(%w[prompt agent]))
    complete("acknowledge_task_briefing", token: token, ids: id_path(task),
      body: { "briefing_hash" => briefing(token, task).fetch("hash") })
    criterion = Criterion.where(task_id: task, kind: "build").sole
    ids = { "id" => task, "cid" => criterion.id }
    complete("start_criterion", token: token, ids: ids)
    complete("pass_criterion", token: token, ids: ids,
      body: { "evidence" => { "kind" => "link", "value" => "https://example.test/work/build" } })
    complete("submit_task", token: token, ids: id_path(task),
      body: { "handoff_note" => "Done; see the evidence.", "work_reference" => "~/work/made-up" })

    run = task_page(task).fetch("runs").sole
    assert_equal "complete", run.fetch("transcript_state")
    assert run.fetch("ended_at"), "the submitted run ended"
    assert_equal 2, run.fetch("entry_count")

    cancelled = claim_task(token, login, "Cancelled mid-run")
    record(token, cancelled, entries(%w[prompt]))
    complete("cancel_task", ids: id_path(cancelled))
    run = task_page(cancelled).fetch("runs").sole
    assert_equal "truncated", run.fetch("transcript_state"), "what the runner had not sent is lost"
    assert run.fetch("ended_at")
  end

  test "at a schema with no run tables yet a claim and a start still work and record no run" do
    # The restore drill runs today's code on the schema before the newest
    # migration (DEPLOY.md, Restore drill): runs are an addition nothing else
    # depends on, so their absence must not stop the loop.
    original = TaskRun.method(:table_exists?)
    TaskRun.define_singleton_method(:table_exists?) { false }
    begin
      login = add_account("Main login", "claude")
      other = add_account("Other provider", "codex")
      seat, token = connect_builder(login)
      task = claim_task(token, login, "Before the run tables")
      report("report_limit", login, seat, task)
      token = start_run(other)
      assert_equal [], briefing(token, task).fetch("previous_runs")
      assert_equal [], task_page(task).fetch("runs")
    ensure
      TaskRun.singleton_class.send(:remove_method, :table_exists?)
    end
    assert_equal original.call, TaskRun.table_exists?
    assert_equal 0, TaskRun.where(task_id: task).count
  end

  test "a retried claim and a retried start add no second run" do
    login = add_account("Main login", "claude")
    other = add_account("Other provider", "codex")
    seat, token = connect_builder(login)
    task = add_ready_task("Retried calls")
    key = new_key("claim")
    2.times do
      call("claim_next_task", token: token, key: key)
      assert_response :ok
      assert_equal task, response.parsed_body.dig("result", "task", "id")
    end
    assert_equal 1, TaskRun.where(task_id: task).count

    report("report_limit", login, seat, task)
    request = pickup("start_seat", other)
    complete("issue_seat_token", token: @helper, ids: id_path(request.fetch("id")))
    second = complete("issue_seat_token", token: @helper, ids: id_path(request.fetch("id"))).fetch("seat_token")
    complete("report_run_started", token: @helper, ids: id_path(seat),
      body: { "credential_id" => other, "observed_at" => @scenario.database_now.utc.iso8601(6), "tool_version" => "9.9.9-made-up" })
    finish(request, [])

    assert_equal [ 1, 2 ], runs(second, task).pluck("position")
    assert_equal [ 1 ], briefing(second, task).fetch("previous_runs").pluck("position")
    assert_equal 1, record(second, task, entries(%w[prompt])).fetch("entry_count")
    assert_equal [ 0, 1 ], TaskRun.where(task_id: task).order(:position).map { |run| TaskRunEntry.where(task_run_id: run.id).count }
  end

  test "transcripts are 404 out of scope, and only the holder of a run the app starts records one" do
    login = add_account("Main login", "claude")
    _seat, token = connect_builder(login)
    task = claim_task(token, login, "Scoped transcripts")
    run = runs(token, task).sole

    lone = @scenario.seat(role: "builder")
    lone_token = @scenario.token_for(lone)
    other_task = add_ready_task("Done on its own")
    call("claim_next_task", token: lone_token, key: new_key("lone-claim"))
    assert_response :ok
    lone_run = runs(lone_token, other_task).sole
    assert_equal [ nil, "unavailable", "connects_on_its_own", "claude" ],
      lone_run.values_at("credential_id", "transcript_state", "unavailable_reason", "provider")

    call("record_transcript", token: lone_token, key: new_key("lone"), ids: id_path(other_task), body: { "entries" => entries(%w[prompt]) })
    assert_response :conflict
    assert_response_matches_contract
    assert_equal "forbidden", response.parsed_body.dig("refusal", "code")
    call("record_transcript", token: lone_token, key: new_key("not-holder"), ids: id_path(task), body: { "entries" => entries(%w[prompt]) })
    assert_response :conflict
    assert_equal "not_holder", response.parsed_body.dig("refusal", "code")
    assert_equal 0, TaskRunEntry.count

    [ [ "get_task_runs", { "id" => task } ], [ "get_task_run_transcript", { "id" => task, "rid" => run.fetch("id") } ] ].each do |operation, ids|
      call(operation, token: lone_token, ids: ids)
      assert_response :not_found, "#{operation} by a seat that does not hold the task"
      assert_response_matches_contract
    end
    call("get_task_run_transcript", token: token, ids: { "id" => task, "rid" => lone_run.fetch("id") })
    assert_response :not_found, "another task's run under this task's path"
    call("get_owner_task_run_transcript", token: @owner, ids: { "id" => task, "rid" => lone_run.fetch("id") })
    assert_response :not_found
    call("get_owner_task_run_transcript", token: @owner, ids: { "id" => task, "rid" => SecureRandom.uuid })
    assert_response :not_found

    other_workspace = Scenario.new
    call("get_owner_task_run_transcript", token: other_workspace.owner_token, ids: { "id" => task, "rid" => run.fetch("id") })
    assert_response :not_found, "another workspace's owner"
    assert_response_matches_contract
  end

  test "recording is idempotent by position, keeps a thread id and a sticky truncated state, and stops at 500 entries" do
    login = add_account("Main login", "claude")
    _seat, token = connect_builder(login)
    task = claim_task(token, login, "Record a transcript")
    events_before = Event.where(workspace_id: @scenario.workspace_id).count

    first = record(token, task, entries(%w[prompt agent]), thread: "made-up-thread")
    again = record(token, task, entries(%w[prompt agent]).map { |entry| entry.merge("text" => "A replaced text.") })
    assert_equal [ 2, "made-up-thread" ], again.values_at("entry_count", "provider_thread_id")
    assert_equal first.except("entry_count"), again.except("entry_count")
    assert_equal [ "Made-up prompt text 0.", "Made-up agent text 1." ],
      transcript(token, task, first.fetch("id")).fetch("entries").pluck("text")
    assert_equal events_before, Event.where(workspace_id: @scenario.workspace_id).count, "recording writes no event"

    assert_equal "complete", record(token, task, [], state: "complete").fetch("transcript_state")
    assert_equal "truncated", record(token, task, [], state: "truncated").fetch("transcript_state")
    assert_equal "truncated", record(token, task, [], state: "complete").fetch("transcript_state"), "truncated stays"

    (2...500).each_slice(50) { |positions| record(token, task, positions.map { |position| entry("agent", position) }) }
    assert_equal 500, runs(token, task).sole.fetch("entry_count")
    call("record_transcript", token: token, key: new_key("past"), ids: id_path(task),
      body: { "entries" => [ entry("note", 500) ] }, check_request: false)
    assert_response :unprocessable_content

    run = TaskRun.find_by!(task_id: task)
    run.update_columns(transcript_state: "recording")
    ActiveRecord::Base.transaction do
      Leverage::TaskRuns.record(@scenario.context, run, entries: [ entry("note", 500), entry("note", 3) ])
    end
    assert_equal [ "truncated", 500 ], [ run.reload.transcript_state, TaskRunEntry.where(task_run_id: run.id).count ]
  end

  test "ready to commit keeps every valid note in transcript order and follows transcript access and deletion" do
    previous = ENV["LEVERAGE_BUILD_COMMANDS_ENABLED"]
    ENV["LEVERAGE_BUILD_COMMANDS_ENABLED"] = "true"
    login = add_account("Main login", "claude")
    _seat, token = connect_builder(login)
    task = claim_task(token, login, "Review the transcript")
    summary = "Ready to commit\n" + JSON.generate(added: [ "a\nfile" ], changed: [], removed: [],
      incomplete: [], message: "Review the transcript", checks: [], evidence: [ "Passed" ])
    record(token, task, [ entry("agent", 0).merge("text" => summary),
      entry("note", 1).merge("text" => "Ready to commit\n[]"),
      entry("note", 2).merge("text" => summary, "truncated" => true) ])
    refute runs(token, task).sole.key?("commit_summaries")
    key = new_key("summary")
    earlier = summary.sub("Passed", "Earlier")
    expected = [ earlier, summary ]
    body = { "entries" => [ entry("note", 4).merge("text" => summary),
      entry("note", 3).merge("text" => earlier), entry("note", 5).merge("text" => "Ready to commit\n{"),
      entry("note", 6).merge("text" => "Ready to commit\n{}"),
      entry("note", 7).merge("text" => summary.sub('"checks":[]', '"checks":[{"command":"make","exit_status":"zero"}]')) ] }
    saved = complete("record_transcript", token: token, key: key, ids: id_path(task), body: body).fetch("run")
    assert_equal expected, saved.fetch("commit_summaries")
    assert_equal expected, task_page(task).fetch("runs").sole.fetch("commit_summaries")
    assert_equal expected, transcript(token, task, saved.fetch("id")).dig("run", "commit_summaries")
    assert_equal expected, owner_transcript(task, saved.fetch("id")).dig("run", "commit_summaries")
    assert_equal expected, runs(token, task).sole.fetch("commit_summaries")
    next_builder = @scenario.seat(role: "builder")
    previous_run = Leverage::Briefing.for(Task.find(task), next_builder).fetch("previous_runs").sole
    refute previous_run.key?("commit_summaries"), "Previous runs only links to the transcript"
    export = read("get_workspace_export", @owner, {})
    assert_equal expected, export.fetch("tasks").sole.fetch("commit_summaries")
    complete("cancel_task", ids: id_path(task))
    complete("delete_task_content", ids: id_path(task))
    refute task_page(task).fetch("runs").sole.key?("commit_summaries")
    replay = complete("record_transcript", token: token, key: key, ids: id_path(task), body: body)
    refute replay.fetch("run").key?("commit_summaries")
    assert_empty read("get_workspace_export", @owner, {}).fetch("tasks")
  ensure
    ENV["LEVERAGE_BUILD_COMMANDS_ENABLED"] = previous
  end

  test "deleting a task's content removes its transcripts and keeps its runs" do
    login = add_account("Main login", "claude")
    _seat, token = connect_builder(login)
    task = claim_task(token, login, "Delete the transcript")
    key = new_key("record")
    body = { "entries" => entries(%w[prompt agent]), "provider_thread_id" => "made-up-thread" }
    assert_equal "made-up-thread", complete("record_transcript", token: token, key: key, ids: id_path(task), body: body)
      .dig("run", "provider_thread_id")
    complete("cancel_task", ids: id_path(task))
    complete("delete_task_content", ids: id_path(task))

    run = task_page(task).fetch("runs").sole
    assert_equal [ 0, nil, "truncated" ], run.values_at("entry_count", "provider_thread_id", "transcript_state")
    assert_empty owner_transcript(task, run.fetch("id")).fetch("entries")
    assert_equal 0, TaskRunEntry.count
    assert_nil complete("record_transcript", token: token, key: key, ids: id_path(task), body: body).dig("run", "provider_thread_id"),
      "the stored answer of the earlier call keeps no thread id"
  end

  private

  def id_path(id) = { "id" => id }

  def complete(operation, token: @owner, ids: {}, key: new_key(operation), body: nil)
    call(operation, token: token, key: key, ids: ids, body: body)
    assert_response :ok, "#{operation}: #{response.body}"
    assert_response_matches_contract
    assert_equal "completed", response.parsed_body.fetch("outcome"), operation
    response.parsed_body["result"]
  end

  def read(operation, token, ids)
    call(operation, token: token, ids: ids)
    assert_response :ok, "#{operation}: #{response.body}"
    assert_response_matches_contract
    response.parsed_body
  end

  def runs(token, task) = read("get_task_runs", token, id_path(task)).fetch("runs")
  def briefing(token, task) = read("get_task_briefing", token, id_path(task)).fetch("briefing")
  def task_page(task) = read("get_task", @owner, id_path(task))
  def transcript(token, task, run) = read("get_task_run_transcript", token, { "id" => task, "rid" => run })
  def owner_transcript(task, run) = read("get_owner_task_run_transcript", @owner, { "id" => task, "rid" => run })

  def entry(kind, position)
    { "position" => position, "kind" => kind, "text" => "Made-up #{kind} text #{position}.", "truncated" => false,
      "recorded_at" => @scenario.database_now.utc.iso8601(6) }
  end

  def entries(kinds) = kinds.each_with_index.map { |kind, position| entry(kind, position) }

  # Record transcript; answers the run as stored.
  def record(token, task, list, state: nil, thread: nil)
    body = { "entries" => list }
    body["state"] = state if state
    body["provider_thread_id"] = thread if thread
    complete("record_transcript", token: token, ids: id_path(task), body: body).fetch("run")
  end

  def events(key) = Event.where(workspace_id: @scenario.workspace_id, command_id: key).order(:seq).to_a

  def pickup(kind, credential_id = nil)
    call("get_helper_next", token: @helper, query: { "wait" => 0 })
    assert_response :ok
    request = response.parsed_body.fetch("request")
    assert request, "the helper receives #{kind}"
    assert_equal kind, request.fetch("kind")
    assert_equal credential_id, request.fetch("credential_id") if credential_id
    request
  end

  def finish(request, checks)
    complete("report_request_result", token: @helper, ids: id_path(request.fetch("id")),
      body: { "result" => { "outcome" => "finished", "tool_version" => nil, "plan" => nil, "account_email" => nil,
                           "checks" => checks.map { |check| { "check" => check, "passed" => true, "failure" => nil } } } })
  end

  def add_account(name, provider)
    id = SecureRandom.uuid
    result = complete("add_credential", body: { "credential_id" => id, "kind" => "login", "provider" => provider,
      "name" => name, "masked_label" => nil, "model" => nil, "effort" => nil, "strength_rank" => nil })
    request = pickup("run_add_checks", id)
    assert_equal result.fetch("helper_request_id"), request.fetch("id")
    finish(request, %w[tool_installed signed_in test_prompt])
    first_read = pickup("read_usage", id)
    complete("report_reading", token: @helper, ids: id_path(id), body: reading(id))
    finish(first_read, %w[reading_taken])
    id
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

  # The helper's hand-over of the next start_seat: the seat's new token,
  # the run started, the request finished.
  def start_run(credential_id)
    request = pickup("start_seat", credential_id)
    seat_token = complete("issue_seat_token", token: @helper, ids: id_path(request.fetch("id"))).fetch("seat_token")
    complete("report_run_started", token: @helper, ids: id_path(request.fetch("seat_id")),
      body: { "credential_id" => credential_id, "observed_at" => @scenario.database_now.utc.iso8601(6),
              "tool_version" => "9.9.9-made-up" })
    finish(request, [])
    seat_token
  end

  def add_ready_task(title)
    task = complete("add_task", body: { "title" => title, "details" => "Made-up goal.", "priority" => "normal",
      "work_reference" => "~/work/made-up", "state" => "backlog" }).fetch("task_id")
    complete("complete_contract", ids: id_path(task), body: { "title" => title, "details" => "Made-up goal.\n\nBuild a sample.",
      "criteria" => [ { "text" => "Build the sample.", "kind" => "build" }, { "text" => "Review it.", "kind" => "review" } ],
      "actions" => [], "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => "~/work/made-up" })
    task
  end

  def claim_task(seat_token, login, title)
    task = add_ready_task(title)
    claimed = complete("claim_next_task", token: seat_token)
    assert_equal login, claimed.fetch("credential_id")
    assert_equal task, claimed.dig("task", "id")
    task
  end

  # The helper's limit or sign-out report on the seat's run on the task.
  # Answers the report's key.
  def report(operation, credential, seat, task, reset_at: :later)
    key = new_key(operation)
    body = { "credential_id" => credential, "seat_id" => seat, "task_id" => task, "review_id" => nil, "job_id" => nil,
             "observed_at" => @scenario.database_now.utc.iso8601(6), "tool_version" => "9.9.9-made-up" }
    if operation == "report_limit"
      reset = (@scenario.database_now + 1.hour).utc.iso8601(6) if reset_at == :later
      body.merge!("window" => "five_hour", "reset_at" => reset)
    end
    complete(operation, token: @helper, key: key, ids: id_path(credential), body: body)
    key
  end
end
