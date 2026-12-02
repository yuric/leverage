module V1
  module Helper
    # The helper, acting as the app, carries Deploy a live app out (PRD
    # FR-174 to FR-180): its image, its start and stop, its receipt and its
    # failures. Each checks the body against its operation's schema and
    # runs its command with the path's action id.
    class ActionsController < ApplicationController
      include AuthenticatesHelper
      include RunsCommands

      def image = report("record_image_digest", "record_image_digest")
      def build_unavailable = report("report_build_unavailable", "report_build_unavailable")
      def start = report("start_deploy", "start_action")
      def stop = report("stop_deploy", "stop_action")
      def receipt = report("record_deploy_receipt", "record_deploy_receipt")
      def deploy_failed = report("report_deploy_failed", "report_deploy_failed")

      private

      def report(operation_id, command)
        run_command(command, params: checked_body(operation_id).merge("id" => uuid_param!(:id)))
      end
    end
  end
end
