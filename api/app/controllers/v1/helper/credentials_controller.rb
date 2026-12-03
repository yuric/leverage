module V1
  module Helper
    # The helper reads which credentials its workspace holds, and reports
    # usage readings, provider limits and sign-outs.
    # A limit or sign-out names exactly one task, review or job. A report
    # that names a job runs its own command (milestone 4 plan RD-40).
    # Each action checks the body and passes it with the path's credential
    # id. The reports have no result. The helper learns what to do next
    # from get_helper_next.
    class CredentialsController < ApplicationController
      include AuthenticatesHelper
      include RunsCommands

      # GET /v1/helper/credentials (list_helper_credentials): the helper's
      # start-up read. The workspace and every credential id it holds, an
      # Add still running included, so that the helper deletes only local
      # secrets of this workspace the server does not list (the owner's
      # answer of 2026-12-03, "Yes, with guards").
      def index
        workspace_id = current_caller.workspace_id
        answer = Leverage::Reads::Snapshot.call(workspace_id) do
          ids = Credential.where(workspace_id: workspace_id).order(:id).pluck(:id)
          discarded = HelperRequest.where(workspace_id: workspace_id, kind: "run_add_checks", state: "failed", result: nil)
            .where.not(finished_at: nil).where("params ->> 'credential_kind' = ?", "login").distinct.order(:credential_id).pluck(:credential_id)
          list = { workspace_id: workspace_id, credential_ids: ids }
          list[:discarded_login_ids] = discarded unless discarded.empty?
          list
        end
        render json: answer
      end

      # POST /v1/helper/credentials/{id}/limit-reached
      def limit_reached = report("report_limit", "report_job_limit", "report_mention_limit")

      # POST /v1/helper/credentials/{id}/signed-out
      def signed_out = report("report_signed_out", "report_job_signed_out", "report_mention_signed_out")

      def readings
        run_command("report_reading", params: checked_body("report_reading").merge("id" => uuid_param!(:id)))
      end

      private

      # operation_id names the body to check and the command a task's or a
      # review's report runs; job_command is the one a job's report runs.
      def report(operation_id, job_command, mention_command)
        body = checked_body(operation_id)
        command = if body["mention_attempt_id"] then mention_command
        elsif body["job_id"] then job_command
        else operation_id
        end
        run_command(command, params: body.merge("id" => uuid_param!(:id)))
      end
    end
  end
end
