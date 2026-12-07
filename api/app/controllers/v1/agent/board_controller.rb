module V1
  module Agent
    # GET /v1/board (FR-213 to FR-215, ADR 0044, proposed): the board of a
    # seat's named projects. Reads::ProjectBoard decides everything: the
    # server setting, the seat, the cursor and the rate limit, in that order.
    class BoardController < BaseController
      def show
        query = request.query_parameters
        page = Leverage::Reads::ProjectBoard.call(current_seat, project_id: query["project_id"]&.to_s,
          cursor: query["cursor"]&.to_s)
        return render json: page.to_h, status: :conflict if page.is_a?(Leverage::Transitions::Refusal)

        render json: page
      rescue BoardReadCount::Limited => e
        response.set_header("Retry-After", e.retry_after.to_s)
        render json: { error: { code: "board_read_limit", message: e.message } }, status: :too_many_requests
      end
    end
  end
end
