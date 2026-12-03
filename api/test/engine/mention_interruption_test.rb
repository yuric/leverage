require "test_helper"
require_relative "entries/gated_flow_support"

class MentionInterruptionTest < ActiveSupport::TestCase
  include GatedFlowSupport

  setup do
    use_scenario
    @account = scenario.credential
    @other = scenario.credential(provider: "codex")
    @seat = scenario.seat(credential: @account, run_state: "running")
    @task = scenario.task(state: "working", builder: @seat)
    @lease = @task.lease_due_at
    @begin_seq = scenario.workspace.reload.last_seq
  end

  def open_attempt(seat = @seat)
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
    result = assert_completed(owner_command("add_comment", { "id" => @task.id, "text" => "Please check.", "mentioned_seat_ids" => [ seat.id ] }))
    id = result.result.fetch("mention_ids").sole
    [ id, start(seat, id) ]
  end

  def start(seat, id) = assert_completed(seat_command(seat, "start_mention", { "id" => id })).result.fetch("attempt_id")

  def report(command, attempt, account: @account, seat: @seat, key: new_key)
    body = { "id" => account.id, "credential_id" => account.id, "seat_id" => seat.id, "mention_attempt_id" => attempt }
    body.merge!("window" => "weekly", "reset_at" => nil, "observed_at" => scenario.database_now.iso8601) if command == "report_mention_limit"
    helper_command(command, body, key: key)
  end

  test "the account at Start survives a switch, Ask again, and late helper reports on the first attempt" do
    id, first = open_attempt
    assert_equal @account.id, Event.find_by!(type: "mention.started", subject_id: id).payload.fetch("credential_id")
    written = events_written { assert_completed report("report_mention_limit", first) }
    assert_equal %w[credential.limit_reached mention.attempt_ended], written.map(&:type)
    assert written.all? { |event| event.task_id.nil? && event.round.nil? }
    assert_equal "interrupted", MentionAttempt.find(first).ending
    assert_equal @lease, @task.reload.lease_due_at
    assert @account.reload.limited_since
    assert_equal [ @seat.id, @lease ], @task.reload.values_at(:holder_seat_id, :lease_due_at)
    assert_equal [ "running", nil, @account.id ], @seat.reload.values_at(:run_state, :run_stop_reason, :run_credential_id)
    scenario.run(@seat, on: @other)
    @seat.update!(run_started_at: scenario.database_now)
    assert_completed owner_command("ask_mention_again", { "id" => id })
    second = start(@seat, id)
    assert_equal @other.id, MentionAttempt.find(second).credential_id
    assert_empty events_written { assert_refused "invalid_state", report("report_mention_signed_out", first, account: @other) }
    written = events_written { assert_completed report("report_mention_signed_out", first) }
    assert_equal %w[credential.signed_out], written.map(&:type)
    assert_equal "signed_out", @account.reload.state
    assert_equal "active", @other.reload.state
    assert_nil MentionAttempt.find(second).ending
    assert_equal [ @seat.id, @lease ], @task.reload.values_at(:holder_seat_id, :lease_due_at)
    assert_equal [ "running", @other.id ], @seat.reload.values_at(:run_state, :run_credential_id)
    assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: @begin_seq)
    assert_empty Leverage::Replay.diff(scenario.workspace_id)
  end

  test "a sign-out during a reply leaves the seat running and the original task lease intact" do
    _, attempt = open_attempt
    running_before = @seat.reload.values_at(:run_state, :run_started_at, :run_stop_reason, :run_credential_id)
    events = events_written { assert_completed report("report_mention_signed_out", attempt) }
    assert_equal %w[credential.signed_out mention.attempt_ended], events.map(&:type)
    assert_equal "signed_out", @account.reload.state
    assert_equal "interrupted", MentionAttempt.find(attempt).ending
    assert_equal running_before, @seat.reload.values_at(:run_state, :run_started_at, :run_stop_reason, :run_credential_id)
    assert_equal [ "working", @seat.id, @lease ], @task.reload.values_at(:state, :holder_seat_id, :lease_due_at)
  end

  test "a late report cannot stop a newer process that uses the same credential" do
    id, first = open_attempt
    assert_completed owner_command("withdraw_mention", { "id" => id })
    @seat.update!(run_started_at: scenario.database_now)
    assert_completed report("report_mention_signed_out", first)
    assert_equal [ "running", @account.id ], @seat.reload.values_at(:run_state, :run_credential_id)
    assert_equal @lease, @task.reload.lease_due_at
  end

  test "unrelated seats and accounts and a Prompt attempt cannot mark a credential" do
    _, first = open_attempt
    other = scenario.seat(credential: @other)
    prompt = scenario.seat
    _, independent = open_attempt(prompt)
    written = events_written do
      assert_refused "invalid_state", report("report_mention_signed_out", first, account: @other)
      assert_refused "invalid_state", report("report_mention_signed_out", first, seat: other)
      assert_refused "invalid_state", report("report_mention_signed_out", independent, seat: prompt)
    end
    assert_empty written
    assert_equal [ "active", "active" ], [ @account.reload.state, @other.reload.state ]
  end
end
