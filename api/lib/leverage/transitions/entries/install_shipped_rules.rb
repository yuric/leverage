module Leverage
  module Transitions
    module Entries
      # Write the shipped rules at startup (UI-5). Missing rules get
      # rule.created and rules still on a superseded default get
      # rule.reverted. Both use the app with no
      # key and take the workspace lock before deciding what to write.
      class InstallShippedRules < Entry
        def load(ctx)
          keys = Rule.where(workspace_id: ctx.workspace.id).pluck(:key)
          @missing = Rules::Shipped.all.any? { |record| !keys.include?(record.key) }
          @superseded = RuleRecords.superseded_shipped_rules(ctx.workspace.id)
        end

        def refusals(_ctx)
          causes = [ state_refusal(nil) ]
          if !@missing && @superseded.empty?
            causes << Refusal.new(code: Contract.state_machine.fetch("unlisted_pair_refusal"))
          end
          causes.compact
        end

        def perform(ctx)
          RuleRecords.install_shipped(ctx) if @missing
          @superseded.each { |rule| RuleRecords.revert(ctx, rule) }
          @result = nil
        end
      end
    end
  end
end
