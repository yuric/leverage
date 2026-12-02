module V1
  module Owner
    class ViewsController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      def index
        render json: Leverage::Reads::SavedViews.list(current_caller.workspace_id)
      end

      def tasks
        tasks = Leverage::Reads::SavedViews.tasks(current_caller.workspace_id, uuid_param!(:id))
        raise NotFound, "No such view" unless tasks

        render json: tasks
      end

      def save = run_command("save_view", params: checked_body("save_view"))
      def remove = run_command("remove_view", params: checked_body("remove_view").merge("id" => uuid_param!(:id)))
    end
  end
end
