module Leverage
  # An owner chat message may grant the seat it mentions one task creation
  # (FR-135). The message holds the project, consumption and lapse.
  module TaskRequests
    module_function

    def source(mention)
      return unless mention&.author_kind == "owner" && mention.source_chat_message_id &&
        mention.source_chat_message_id == mention.owner_chat_message_id

      ChatMessage.find_by(workspace_id: mention.workspace_id, id: mention.source_chat_message_id, task_requested: true)
    end

    def available?(message)
      message && message.deleted_at.nil? && message.requested_task_id.nil? && message.request_lapsed_at.nil?
    end

    def lapse(ctx, mention)
      message = source(mention)
      return unless message && message.requested_task_id.nil? && message.request_lapsed_at.nil?

      message.update!(request_lapsed_at: ctx.at)
    end
  end
end
