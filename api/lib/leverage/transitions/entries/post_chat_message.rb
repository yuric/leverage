module Leverage
  module Transitions
    module Entries
      class PostChatMessage < Entry
        def load(ctx)
          params = ctx.request.params
          @text = Mentions.text(params.fetch("text"))
          @targets = Mentions.targets(ctx.workspace, params.fetch("mentioned_seat_ids", []))
          @task = Task.find_by!(workspace_id: ctx.workspace.id, id: params["task_id"]) if params["task_id"]
          @delegate = params["delegate"]
          @request = params["new_task_request"]
          @requested_project = Project.find_by!(workspace_id: ctx.workspace.id, id: @request["project_id"]) if @request && @request["project_id"]
        end

        def refusals(_ctx)
          return [ "invalid_state" ] if !@text || @targets.any?(&:nil?) || (@delegate || @request) && @targets.size != 1
          return [ "invalid_state" ] if @targets.any? && (@task&.state == "cancelled" || @task&.content_deleted_at)
          return [ "invalid_state" ] if @requested_project&.content_deleted_at
          return [] unless @delegate
          return [ "invalid_state" ] unless @task
          Delegations.set_refusals(@task, @targets.sole)
        end

        def perform(ctx)
          message, posted = Mentions.post_chat(ctx, @text, task_id: @task&.id, request: @request)
          ids = @targets.map { |seat| Mentions.create(ctx, seat.id, message, posted).id }
          Delegations.set(ctx, @task, @targets.sole, cause: posted) if @delegate
          @result = { "message_id" => message.id, "mention_ids" => ids }
        end
      end
    end
  end
end
