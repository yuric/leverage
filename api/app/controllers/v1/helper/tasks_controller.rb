module V1
  module Helper
    # The helper's reports on a submitted task's work snapshot (PRD FR-173):
    # each checks the body against its operation's schema and runs its
    # command with the path's task id.
    class TasksController < ApplicationController
      include AuthenticatesHelper
      include RunsCommands

      # POST /v1/helper/tasks/{id}/snapshot
      def snapshot = report("record_work_snapshot", "record_work_snapshot")

      # POST /v1/helper/tasks/{id}/snapshot-failed
      def snapshot_failed = report("report_snapshot_failed", "report_snapshot_failed")

      private

      def report(operation_id, command)
        run_command(command, params: checked_body(operation_id).merge("id" => uuid_param!(:id)))
      end
    end
  end
end
