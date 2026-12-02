module Leverage
  module Transitions
    module Entries
      class ReportMentionSignedOut < ReportMentionLimit
        def kind = "signed_out"

        private

        def limit_report = {}
      end
    end
  end
end
