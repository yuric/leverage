module Leverage
  module Transitions
    # Why a command was refused (IF-4): code is a registry refusal. An
    # optional reason explains it, and rule_id names the rule when it blocked
    # the command.
    Refusal = Data.define(:code, :rule_id, :reason, :task_id) do
      def initialize(code:, rule_id: nil, reason: nil, task_id: nil)
        super(code: code.to_s, rule_id: rule_id, reason: reason, task_id: task_id)
      end

      # The rendered form, the contract's Refusal. The task ID is private
      # to the receipt and allows deletion to clear only this task's text.
      def to_h = { "code" => code, "rule_id" => rule_id, "reason" => reason }
    end
  end
end
