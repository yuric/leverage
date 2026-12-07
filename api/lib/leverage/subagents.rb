module Leverage
  # FR-219, ADR 0046 item 5: subagents inside a seat's build or review run
  # stay off until this server's LEVERAGE_SUBAGENTS_ENABLED is exactly
  # "true". No command, setting, screen or agent call changes it.
  module Subagents
    module_function

    def enabled? = ENV.fetch("LEVERAGE_SUBAGENTS_ENABLED", nil) == "true"
  end
end
