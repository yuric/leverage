module Leverage
  module Transitions
    module Entries
      class DowngradeTag < TagEntry
        def load(ctx)
          super
          raise Invalid, "Give a reason for the warning." if @params["reason"].blank?
        end

        def refusals(ctx)
          codes = super
          codes << "invalid_state" unless TaskTags.blocked?(@tag)
          codes
        end

        def perform(ctx)
          TaskTags.change(ctx, @task, @tag, "warning", nil, reason: @params.fetch("reason"))
        end
      end
    end
  end
end
