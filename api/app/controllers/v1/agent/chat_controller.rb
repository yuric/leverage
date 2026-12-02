module V1
  module Agent
    class ChatController < BaseController
      def index
        page = Leverage::Reads::Chat.call(current_seat.workspace_id, before: (uuid_query!(:before) if params.key?(:before)), seat: current_seat)
        return render json: page.to_h, status: :conflict if page.is_a?(Leverage::Transitions::Refusal)

        render json: page
      end
    end
  end
end
