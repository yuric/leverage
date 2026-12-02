require "test_helper"
require_relative "../engine/entries/jobs_support"

class MentionStartRaceTest < CommittingTestCase
  include JobsSupport

  test "two starts against one waiting mention produce one attempt and one refusal" do
    seat = own_seat
    setup_seq = scenario.workspace.reload.last_seq
    assert_completed seat_command(seat, "declare_capabilities", { "capabilities" => [ "mention" ] })
    posted = assert_completed owner_command("post_chat_message",
      { "text" => "A made-up question", "mentioned_seat_ids" => [ seat.id ] })
    id = posted.result.fetch("mention_ids").sole
    requests = Array.new(2) { seat_request(seat, "start_mention", { "id" => id }) }

    ready = Concurrent::CountDownLatch.new(requests.size)
    start = Concurrent::CountDownLatch.new(1)
    calls = requests.map do |request|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready.count_down
          raise "Timed out waiting for both mention starts" unless start.wait(10)
          T.apply(request)
        end
      end
    end
    assert ready.wait(10)
    start.count_down
    outcomes = calls.map(&:value)

    ActiveRecord::Base.uncached do
      assert_equal 1, outcomes.count(&:completed?)
      assert_refused "invalid_state", outcomes.find(&:refused?)
      attempt = MentionAttempt.where(workspace_id: scenario.workspace_id, mention_id: id).sole
      assert_equal attempt.id, outcomes.find(&:completed?).result.fetch("attempt_id")
      assert_equal "started", Mention.find(id).state
      assert_nil attempt.ended_at
      assert_equal [ attempt.id ], Event.where(workspace_id: scenario.workspace_id, type: "mention.started", subject_id: id)
        .pluck(Arel.sql("payload->>'attempt_id'"))
      assert_empty Leverage::Replay.diff(scenario.workspace_id)
      assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: setup_seq)
      assert_completed owner_command("withdraw_mention", { "id" => id })
    end
  ensure
    start&.count_down
    calls&.each { |thread| thread.join(10) }
    Command.where(workspace_id: scenario.workspace_id).delete_all
  end
end
