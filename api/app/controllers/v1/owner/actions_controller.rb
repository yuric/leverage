module V1
  module Owner
    class ActionsController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      def approve = control("approve_action")
      def stop = control("stop_action")
      def waive = control("waive_action")
      def mark_done = control("mark_action_done")
      def overturn = control("overturn_approval")
      # Hosted apps (FR-175, FR-180, FR-187).
      def retry_build = control("retry_build")
      def retry_deploy = control("retry_deploy")
      def share = control("set_app_share")
      def remove_app = control("remove_app")
      # Rename app (FR-205).
      def rename = control("rename_app")
      def read_app_name = control("read_app_name")

      private

      def control(command)
        run_command(command, params: checked_body(command).merge("id" => uuid_param!(:id)))
      end
    end
  end
end
