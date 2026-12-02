module V1
  module Owner
    class ChatController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      def index
        render json: Leverage::Reads::Chat.call(current_caller.workspace_id, before: (uuid_query!(:before) if params.key?(:before)), owner: true)
      end

      def create = run_command("post_chat_message", params: checked_body("post_chat_message"))

      def delete_content
        run_command("delete_chat_message", params: checked_body("delete_chat_message").merge("id" => uuid_param!(:id)))
      end
    end
  end
end
