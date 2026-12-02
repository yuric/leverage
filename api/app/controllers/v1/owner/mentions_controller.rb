module V1
  module Owner
    class MentionsController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      def withdraw = control("withdraw_mention")
      def ask_again = control("ask_mention_again")
      def reply = control("reply_to_agent_mention")
      def dismiss = control("dismiss_agent_mention")

      private

      def control(command)
        run_command(command, params: checked_body(command).merge("id" => uuid_param!(:id)))
      end
    end
  end
end
