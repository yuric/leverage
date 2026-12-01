module V1
  module Owner
    # Export workspace (FR-085): only a signed-in owner session reads it,
    # and no cache keeps the private copy.
    class ExportsController < ApplicationController
      include AuthenticatesOwner

      def show
        no_store
        render json: Leverage::Reads::WorkspaceExport.call(current_caller.workspace_id)
      end
    end
  end
end
