module V1
  module Owner
    class DirectionController < ApplicationController
      include AuthenticatesOwner

      def floor
        since = params[:since]
        raise Malformed, "since must be a date and time with a time zone" unless since.is_a?(String) && since.match?(/(?:Z|[+-]\d{2}:\d{2})\z/i)

        begin
          midnight = Time.iso8601(since)
        rescue ArgumentError
          raise Malformed, "since must be a date and time with a time zone"
        end
        render json: Leverage::Reads::AgentFloor.call(current_caller.workspace_id, since: midnight)
      end

      def search
        query = params[:q]
        raise Malformed, "q must be a search string" unless query.is_a?(String) && !query.include?("\0")

        render json: Leverage::Reads::WorkspaceSearch.call(current_caller.workspace_id, query: query)
      end
    end
  end
end
