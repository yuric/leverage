module V1
  module Owner
    # The owner's task calls: add a task, complete its contract, cancel it,
    # allow one more round, and read its page (milestone 2 plan SC-1, SC-9).
    #
    # A command checks its body against the contract's schema (400 malformed,
    # 422 invalid), then its path id (404), and then runs the entry with the
    # body and the id as params (IN-13).
    class TasksController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      def show
        page = Leverage::Reads::TaskPage.call(current_caller.workspace_id, uuid_param!(:id))
        raise NotFound, "No such task" unless page

        render json: page
      end

      # GET /v1/owner/tasks/{id}/runs/{rid}/transcript: one run's
      # transcript for the task page (FR-202, FR-204).
      def transcript
        task = Task.find_by(id: uuid_param!(:id), workspace_id: current_caller.workspace_id) || raise(NotFound, "No such task")
        answer = Leverage::TaskRuns.transcript(task, uuid_param!(:rid), :owner)
        raise NotFound, "No such run" unless answer

        render json: answer
      end

      def create
        run_command("add_task", params: checked_body("add_task"))
      end

      def complete_contract
        run_command("complete_contract", params: checked_body("complete_contract").merge("id" => uuid_param!(:id)))
      end

      def cancel
        run_command("cancel", params: checked_body("cancel_task").merge("id" => uuid_param!(:id)))
      end

      def allow_another_round
        run_command("allow_another_round", params: checked_body("allow_another_round").merge("id" => uuid_param!(:id)))
      end

      # The owner's controls of milestone 3 (plan HE-24, HE-25): Add task
      # into the Backlog from Ideas, Edit contract (the Complete
      # contract body), and hold and resume.
      def promote = control("promote_task", "promote")
      def contract = control("edit_contract", "edit_contract")
      def hold = control("hold_task", "hold")
      def resume = control("resume_task", "resume")

      # Draft contract (milestone 4 plan §2.3, RD-37): asks a planner to draft
      # the task's contract. It takes no body; the entry queues the job and
      # answers its id.
      def draft_contract = control("draft_contract", "draft_contract")

      def priority = control("change_task_priority", "change_task_priority")
      def project = control("change_task_project", "change_task_project")
      def cap = control("change_task_cap", "change_task_cap")
      def rework = control("return_for_rework", "return_for_rework")
      def offer_again = control("offer_task_again", "offer_task_again")
      # FR-173: Try again on Work snapshot failed.
      def retry_snapshot = control("retry_snapshot", "retry_snapshot")
      def grant_access = control("grant_access", "grant_access")
      def add_comment = control("add_task_comment", "add_comment")

      def set_delegate = control("set_delegate", "set_delegate")
      def clear_delegate = control("clear_delegate", "clear_delegate")
      def set_labels = control("set_task_labels", "set_task_labels")

      def add_tag = control("add_tag", "add_tag")
      def change_tag = tag_control("change_tag", "change_tag")
      def remove_tag = tag_control("remove_tag", "remove_tag")
      def resolve_tag = tag_control("resolve_task_tag", "resolve_tag")
      def offer_blocked_again = control("offer_blocked_task_again", "offer_blocked_task_again")
      def remove_wait = control("remove_wait", "remove_wait")

      def save_access_response
        run_command("save_access_response", params: checked_body("save_access_response").merge("id" => uuid_param!(:id), "rid" => uuid_param!(:rid)))
      end

      def delete_content
        body = checked_body("delete_task_content")
        run_command("delete_content", params: body.merge("task_id" => uuid_param!(:id)))
      end

      private

      def tag_control(operation_id, command)
        run_command(command, params: checked_body(operation_id).merge("id" => uuid_param!(:id), "tid" => uuid_param!(:tid)))
      end

      # operation_id names the body to check, command the entry to run.
      def control(operation_id, command)
        run_command(command, params: checked_body(operation_id).merge("id" => uuid_param!(:id)))
      end
    end
  end
end
