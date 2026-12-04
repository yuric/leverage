require "test_helper"
require_relative "entries/gated_flow_support"

# Test 3 (PRD L836) through the actual chat, mention and delegation entries.
class StateTableChatTest < ActiveSupport::TestCase
  include GatedFlowSupport

  COMMANDS = (T::Table::CHAT + %w[mention_attempt_expiry]).freeze
  DELEGATION_FIELDS = %i[state holder_seat_id lease_due_at lease_time_left_while_paused].freeze

  StateTableCases.define(self, COMMANDS) do |kase|
    use_scenario
    if kase.from
      verify_delegation(kase)
    else
      verify_chat(kase)
    end
  end

  private

  def verify_delegation(kase)
    seat = own_seat
    setting = kase.command == "set_delegate"
    task = setting ? undelegated_task(kase.from, seat) : delegated_task(kase.from, seat)
    before = task.values_at(*DELEGATION_FIELDS)
    delegate = task.delegate_seat_id
    params = { "id" => task.id }
    params["delegate_seat_id"] = seat.id if setting

    written = events_written do
      result = owner_command(kase.command, params)
      kase.refusal ? assert_refused(kase.refusal, result) : assert_completed(result)
    end
    task.reload
    assert_equal kase.events, types(written), kase.name
    assert_equal kase.to || kase.from, task.state, kase.name
    assert_equal before, task.values_at(*DELEGATION_FIELDS), kase.name
    if kase.refusal
      delegate ? assert_equal(delegate, task.delegate_seat_id) : assert_nil(task.delegate_seat_id)
    elsif setting
      assert_equal seat.id, task.delegate_seat_id
    else
      assert_nil task.delegate_seat_id
      assert_equal({ "delegate_seat_id" => seat.id, "reason" => "owner_cleared" }, written.sole.payload)
    end
  end

  def undelegated_task(state, seat)
    if state == "finishing"
      scenario.finishing_task(builder: seat, actions: [ { state: "approved" } ])
    else
      scenario.task(state: state, builder: seat)
    end
  end

  def delegated_task(state, seat)
    early = %w[ideas backlog ready].include?(state)
    actions = state == "finishing" ? [ { description: "Publish the example." } ] : []
    task = scenario.task(state: early ? state : "ready", builder: seat, actions: actions)
    assert_completed owner_command("set_delegate", { "id" => task.id, "delegate_seat_id" => seat.id })
    return task.reload if early
    if state == "cancelled"
      assert_completed owner_command("cancel", { "id" => task.id })
      return task.reload
    end

    assert_completed seat_command(seat, "claim")
    return task.reload if state == "working"

    acknowledge(seat, task)
    Criterion.where(task_id: task.id, kind: "build").each do |criterion|
      assert_completed seat_command(seat, "pass_criterion", { "id" => task.id, "cid" => criterion.id,
        "evidence" => { "kind" => "note", "value" => "An example result." } })
    end
    assert_completed seat_command(seat, "submit", submit_body(task))
    return task.reload if state == "in_review"

    reviewer = own_seat(role: "reviewer")
    review = scenario.review(task.reload, reviewer: reviewer)
    assert_completed seat_command(reviewer, "acknowledge_review_briefing", { "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: reviewer, review: review) })
    assert_completed seat_command(reviewer, "pass_review", pass_body(review))
    task.reload
  end

  def verify_chat(kase)
    command = kase.command
    case command
    when "post_chat_message"
      seat = own_seat
      task = scenario.task(state: "ready")
      expect_events(kase, after: %w[mention.created task.delegated]) do
        owner_command(command, { "text" => "Please take this task.", "task_id" => task.id,
          "mentioned_seat_ids" => [ seat.id ], "delegate" => true })
      end
    when "start_mention"
      seat = own_seat
      _, mention = post_mention(seat)
      expect_events(kase) { seat_command(seat, command, { "id" => mention }) }
    when "reply_to_mention"
      seat = own_seat
      task = scenario.task(state: "working", builder: seat)
      declare(seat)
      comment = assert_completed owner_command("add_comment", { "id" => task.id, "text" => "Please check.",
        "mentioned_seat_ids" => [ seat.id ] })
      mention = comment.result.fetch("mention_ids").sole
      attempt = start(seat, mention)
      lease = task.lease_due_at
      expect_events(kase, before: %w[comment.added]) { reply(seat, mention, attempt) }
      assert_equal lease, task.reload.lease_due_at
    when "report_mention_cost"
      seat = own_seat
      _, mention, attempt = open_attempt(seat)
      assert_completed owner_command("withdraw_mention", { "id" => mention })
      expect_events(kase) do
        seat_command(seat, command, { "id" => mention, "attempt_id" => attempt.id, "tokens" => 7, "spend" => 0.25 })
      end
    when "fail_mention"
      seat = own_seat
      _, mention, attempt = open_attempt(seat)
      expect_events(kase) { seat_command(seat, command, { "id" => mention, "attempt_id" => attempt.id }) }
      assert_equal "failed", attempt.reload.ending
    when "delete_chat_message", "withdraw_mention"
      message, mention = open_attempt(own_seat)
      if command == "delete_chat_message"
        expect_events(kase, after: %w[mention.attempt_ended mention.withdrawn]) { owner_command(command, { "id" => message }) }
      else
        expect_events(kase, before: %w[mention.attempt_ended]) { owner_command(command, { "id" => mention }) }
      end
    when "ask_mention_again", "mention_attempt_expiry"
      _, mention, attempt = open_attempt(own_seat)
      due = scenario.database_now - 1.second
      attempt.update!(opened_at: due - 10.minutes, ends_at: due)
      if command == "ask_mention_again"
        assert_completed timer("mention_attempt_expiry")
        expect_events(kase) { owner_command(command, { "id" => mention }) }
      else
        expect_events(kase) { timer(command) }
        assert_equal "timed_out", attempt.reload.ending
        assert_equal due, attempt.ended_at
      end
    when "reply_to_agent_mention", "dismiss_agent_mention"
      verify_owner_mention(kase)
    when "report_mention_limit", "report_mention_signed_out"
      verify_interruption(kase)
    else
      flunk "No fixture for #{command}"
    end
  end

  def verify_owner_mention(kase)
    seat = own_seat
    _, mention, attempt = open_attempt(seat)
    result = assert_completed reply(seat, mention, attempt.id, mentions: [ { "alias" => "owner" } ])
    id = result.result.fetch("outcomes").sole.fetch("mention_id")
    if kase.command == "reply_to_agent_mention"
      expect_events(kase, before: %w[chat.message_posted], after: %w[inbox.resolved]) do
        owner_command(kase.command, { "id" => id, "text" => "Thanks for checking." })
      end
    else
      expect_events(kase, after: %w[inbox.resolved]) { owner_command(kase.command, { "id" => id }) }
    end
  end

  def verify_interruption(kase)
    seat = running_seat
    task = scenario.task(state: "working", builder: seat)
    _, _, attempt = open_attempt(seat)
    lease = task.lease_due_at
    body = { "id" => seat.credential_id, "credential_id" => seat.credential_id, "seat_id" => seat.id,
      "mention_attempt_id" => attempt.id, "observed_at" => scenario.database_now.utc.iso8601(6),
      "tool_version" => "0.0.0-made-up" }
    body.merge!("window" => "weekly", "reset_at" => nil) if kase.command == "report_mention_limit"
    expect_events(kase, after: %w[mention.attempt_ended]) { helper_command(kase.command, body) }
    assert_equal "interrupted", attempt.reload.ending
    assert_equal [ seat.id, lease ], task.reload.values_at(:holder_seat_id, :lease_due_at)
  end

  def expect_events(kase, before: [], after: [])
    allowed = kase.conditional_events.pluck("event")
    assert_empty (before + after) - allowed, kase.name
    written = events_written { assert_completed yield }
    assert_equal before + kase.events + after, types(written), kase.name
  end

  def declare(seat)
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
  end

  def post_mention(seat)
    declare(seat)
    outcome = assert_completed owner_command("post_chat_message",
      { "text" => "Please check the example.", "mentioned_seat_ids" => [ seat.id ] })
    [ outcome.result.fetch("message_id"), outcome.result.fetch("mention_ids").sole ]
  end

  def start(seat, mention)
    assert_completed(seat_command(seat, "start_mention", { "id" => mention })).result.fetch("attempt_id")
  end

  def open_attempt(seat)
    message, mention = post_mention(seat)
    [ message, mention, MentionAttempt.find(start(seat, mention)) ]
  end

  def reply(seat, mention, attempt, mentions: [])
    seat_command(seat, "reply_to_mention", { "id" => mention, "attempt_id" => attempt, "text" => "I checked.", "mentions" => mentions })
  end
end
