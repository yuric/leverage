require "json_schemer"

module Leverage
  module Transitions
    module Entries
      # Applies a partial update to the locked workspace (AP-39).
      class ChangeWorkspaceSettings < Entry
        PLAN_COUNT = "plan_agents_count".freeze
        SCHEMA = JSONSchemer.schema(Contract.openapi.fetch("components").fetch("schemas").fetch("ChangeWorkspaceSettingsRequest"))

        def load(ctx)
          raise Invalid, "The settings must match the contract." unless SCHEMA.valid?(ctx.request.params)
          # FR-208 (proposed): the plan's agents count, only while the switch
          # is on.
          return unless ctx.request.params.key?(PLAN_COUNT) && !AgentManagement.enabled?

          raise Invalid, AgentManagement.unknown_field(PLAN_COUNT)
        end

        def refusals(_ctx) = [ state_refusal(nil) ].compact

        def perform(ctx)
          params = ctx.request.params
          values = params.except(PLAN_COUNT)
          values = values.merge(PLAN_COUNT => params[PLAN_COUNT], "plan_agents_count_sent_at" => ctx.at) if params.key?(PLAN_COUNT)
          ctx.workspace.update!(values)
          ctx.emit("workspace.settings_changed")
          @result = Reads::WorkspaceSettings.from(ctx.workspace)
        end
      end
    end
  end
end
