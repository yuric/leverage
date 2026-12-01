module Leverage
  module Rules
    module Checkers
      module NotifyReclaimedTaskWaiting
        module_function

        # Only the reclaim wait timer asks at this hook, once the task
        # reaches the current rule version's deadline in Ready.
        def call(version:, request:, task:)
          AppCheckers::Result.new(result: "applied", reason: nil, effect: ReclaimWait::ITEM)
        end
      end
    end
  end
end
