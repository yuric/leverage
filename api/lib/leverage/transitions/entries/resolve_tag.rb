module Leverage
  module Transitions
    module Entries
      class ResolveTag < TagEntry
        def load(ctx)
          super
          return unless @seat

          @evidence = @params.fetch("evidence", {})
          problem = LinkRules.evidence_problem(@evidence["kind"], @evidence["value"])
          raise Invalid, problem if problem
        end

        def refusals(ctx)
          codes = super
          codes << "invalid_state" unless TaskTags.blocked?(@tag) || TaskTags.waiting_row?(@tag)
          codes
        end

        def perform(ctx)
          TaskTags.resolve(ctx, @task, @tag, @seat ? "holder" : "owner", evidence: @evidence)
        end
      end
    end
  end
end
