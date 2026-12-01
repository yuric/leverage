module Leverage
  module Rules
    module Checkers
      module CommentRenewsClaim
        module_function

        def call(version:, request:, task:)
          effect = "claim_renewed" if task.holder_seat_id == request.requester_id && request.requester_kind == "seat"
          AppCheckers::Result.new(result: "applied", reason: nil, effect: effect)
        end
      end
    end
  end
end
