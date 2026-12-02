require "test_helper"
require_relative "entries/gated_flow_support"

class MentionFlowTest < ActiveSupport::TestCase
  include GatedFlowSupport

  setup do
    use_scenario
    @seat = scenario.seat
    @other = scenario.seat
  end

  def declare(seat)
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
  end

  def post(text, *seats, **extra)
    assert_completed owner_command("post_chat_message", { "text" => text, "mentioned_seat_ids" => seats.map(&:id) }.merge(extra.stringify_keys))
  end

  def start(seat, id)
    assert_completed(seat_command(seat, "start_mention", { "id" => id })).result.fetch("attempt_id")
  end

  test "two mentioned builders each reply once while keeping their work and another seat cannot start their attempt" do
    [ @seat, @other ].each { |seat| declare(seat) }
    held = scenario.task(state: "working", builder: @seat)
    lease = held.lease_due_at
    result = post("  Please check this.  ", @seat, @other).result
    ids = result.fetch("mention_ids")
    assert_equal "Please check this.", ChatMessage.find(result.fetch("message_id")).text
    assert_equal ids.first, Leverage::Reads::NextItem.call(@seat).fetch("id")
    assert_refused "forbidden", seat_command(@other, "start_mention", { "id" => ids.first })
    [ @seat, @other ].zip(ids).each do |seat, id|
      attempt = start(seat, id)
      assert_refused "invalid_state", seat_command(seat, "start_mention", { "id" => id })
      body = { "id" => id, "attempt_id" => attempt, "text" => " Checked. " }
      key = new_key
      reply = assert_completed(seat_command(seat, "reply_to_mention", body, key: key))
      assert_empty events_written { assert_equal reply.result, assert_completed(seat_command(seat, "reply_to_mention", body, key: key)).result }
      assert_refused "invalid_state", seat_command(seat, "reply_to_mention", body)
      assert_equal "replied", MentionAttempt.find(attempt).ending
    end
    assert_equal [ lease, @seat.id ], held.reload.values_at(:lease_due_at, :holder_seat_id)
    assert_equal 3, ChatMessage.where(workspace_id: scenario.workspace_id).count
  end

  test "an undeclared or paused seat or a paused billing project cannot start a mention" do
    project = scenario.project
    task = scenario.task(project: project)
    id = post("Please check.", @seat, task_id: task.id).result.fetch("mention_ids").sole
    assert_refused "invalid_state", seat_command(@seat, "start_mention", { "id" => id })
    declare(@seat)
    @seat.update!(paused: true)
    assert_refused "invalid_state", seat_command(@seat, "start_mention", { "id" => id })
    @seat.update!(paused: false)
    project.update!(paused: true)
    refute_equal "mention", Leverage::Reads::NextItem.call(@seat).fetch("kind")
    assert_refused "invalid_state", seat_command(@seat, "start_mention", { "id" => id })
  end
end
