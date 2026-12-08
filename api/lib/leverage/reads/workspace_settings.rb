module Leverage
  module Reads
    module WorkspaceSettings
      FIELDS = Contract.openapi.fetch("components").fetch("schemas").fetch("WorkspaceSettings").fetch("required")

      module_function

      def call(workspace_id) = from(Workspace.find(workspace_id))

      # While LEVERAGE_AGENT_MANAGEMENT_ENABLED is on (the default), the read
      # also says so, with the plan's agents count the app last sent (FR-207,
      # FR-208); while it is off it carries no new field.
      def from(workspace)
        settings = workspace.attributes.slice(*FIELDS)
        return settings unless AgentManagement.enabled?

        settings.merge("agent_management" => true, "plan_agents_count" => workspace.plan_agents_count,
          "plan_agents_count_sent_at" => Shapes.time(workspace.plan_agents_count_sent_at))
      end
    end
  end
end
