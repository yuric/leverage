require "test_helper"
require "timeout"

class SettlementWorkerTest < ActiveSupport::TestCase
  test "a blocked Stripe call leaves the worker's main loop free and finishes on shutdown" do
    entered = Queue.new
    release = Queue.new
    stopping = false
    queue = Object.new
    queue.define_singleton_method(:deliver_next) do
      entered << Thread.current
      release.pop
      true
    end

    worker = Billing::SettlementWorker.start(queue: queue) { stopping }
    Timeout.timeout(5) { assert_equal worker, entered.pop }
    refute_equal Thread.current, worker
    stopping = true
    release << true
    assert worker.join(5)
    assert entered.empty?
  ensure
    stopping = true
    release << true
    worker&.join(5)
  end
end
