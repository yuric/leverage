module Leverage
  module Transitions
    module Entries
      class DeleteChatMessage < Entry
        def load(ctx) = @message = ChatMessage.find_by!(workspace_id: ctx.workspace.id, id: ctx.request.params.fetch("id"))
        def refusals(_ctx) = @message.deleted_at ? [ "invalid_state" ] : []

        def perform(ctx)
          @message.update!(text: nil, deleted_at: ctx.at)
          event = ctx.emit("chat.message_deleted", subject: @message, payload: {})
          Mentions.withdraw_all(ctx, Mention.where(source_chat_message_id: @message.id), cause: event)
        end
      end
    end
  end
end
