# A request the server queues for the helper on the owner's Mac (milestone 2
# plan IN-22, IN-23).
# An Active Record class with no callbacks and no logic (milestone 2 plan §2.1).
class HelperRequest < ApplicationRecord
  # The result of a request failed by a new helper token: no check ran
  # under the new helper and nothing was reported.
  INTERRUPTED_RESULT = {
    "outcome" => "failed", "checks" => [], "tool_version" => nil, "plan" => nil, "account_email" => nil
  }.freeze
end
