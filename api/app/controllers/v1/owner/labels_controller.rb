module V1
  module Owner
    class LabelsController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      def index
        scope = Leverage::Labels.active(current_caller.workspace_id)
        labels = Leverage::Labels.ordered(scope).map { |label| Leverage::Reads::Shapes.workspace_label(label) }
        render json: { labels: labels }
      end

      def create = run_command("create_label", params: checked_body("create_label"))
      def change = control("change_label")
      def remove = control("remove_label")

      private

      def control(command)
        run_command(command, params: checked_body(command).merge("id" => uuid_param!(:id)))
      end
    end
  end
end
