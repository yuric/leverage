module Leverage
  module Transitions
    module Entries
      # Only the owner sets the entire ordered list. The event carries no
      # command text so deleting the project can erase it (FR-216).
      class SetProjectBuildCommands < Entry
        def load(ctx)
          @project = Project.find_by(id: ctx.request.params["id"], workspace_id: ctx.workspace.id) ||
            raise(NotFound, "No such project")
          @commands = ctx.request.params["build_commands"]
        end

        def refusals(ctx)
          return [ "forbidden" ] unless ctx.request.caller_kind == "owner"
          return [ "invalid_state" ] unless BuildCommands.enabled? && !@project.content_deleted_at
          return [ "invalid_build_commands" ] unless BuildCommands.valid?(@commands)

          [ state_refusal(nil) ].compact
        end

        def perform(ctx)
          @project.update!(build_commands: @commands)
          ctx.emit("project.build_commands_changed", project_id: @project.id)
        end
      end
    end
  end
end
