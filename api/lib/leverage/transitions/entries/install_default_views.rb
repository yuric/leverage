module Leverage
  module Transitions
    module Entries
      class InstallDefaultViews < Entry
        def refusals(_ctx)
          [ state_refusal(nil) ].compact
        end

        def perform(ctx)
          SavedViews.install(ctx)
          @result = nil
        end
      end
    end
  end
end
