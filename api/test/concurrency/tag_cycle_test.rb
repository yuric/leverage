require "test_helper"
require_relative "../engine/entries/jobs_support"

class TagCycleTest < CommittingTestCase
  include JobsSupport

  test "two owners adding opposite edges at once can commit only one Blocked tag" do
    a, b = Array.new(2) { scenario.task }
    requests = [ [ a, b ], [ b, a ] ].map do |source, target|
      owner_request("add_tag", { "id" => source.id, "kind" => "blocked", "target_task_id" => target.id })
    end
    ready = Concurrent::CountDownLatch.new(2)
    start = Concurrent::CountDownLatch.new(1)
    calls = requests.map do |request|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready.count_down
          raise "Timed out waiting for both tag writers" unless start.wait(10)
          T.apply(request)
        end
      end
    end
    assert ready.wait(10)
    start.count_down
    outcomes = calls.map(&:value)
    assert_equal 1, outcomes.count(&:completed?)
    assert_refused "dependency_cycle", outcomes.find(&:refused?)
    ActiveRecord::Base.uncached do
      assert_equal 1, TaskTag.where(workspace_id: scenario.workspace_id).count
      assert_empty Leverage::Replay.diff(scenario.workspace_id)
      assert_empty Leverage::LogAudit.call(scenario.workspace_id, after_seq: Event.where(task_id: [ a.id, b.id ], type: "task.created").maximum(:seq))
    end
  ensure
    start&.count_down
    calls&.each { |thread| thread.join(10) }
    Command.where(workspace_id: scenario.workspace_id).delete_all
  end
end
