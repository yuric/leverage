module V1
  module Owner
    # GET /v1/owner/analytics (get_analytics; FR-155, FR-168, FR-169): the
    # Analytics section's figures for a period, the Mac's time zone and a
    # project, or with figure (and value) the tasks behind one figure.
    #
    # The query is checked here, as the events tail's is: a period outside
    # the contract's list, a time zone that is not an IANA name, a project
    # id that is neither a UUID nor "none", a figure outside the list or a
    # value the figure does not take is 400 malformed. Another workspace's
    # project, or none at all, is 404 not_found. The read writes nothing.
    class AnalyticsController < ApplicationController
      include AuthenticatesOwner

      Analytics = Leverage::Reads::Analytics
      UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      def show
        workspace_id = current_caller.workspace_id
        project_id = project_param(workspace_id)
        figure = figure_param
        render json: Analytics.call(workspace_id, period: period_param, time_zone: time_zone_param,
          project_id: project_id, figure: figure, value: value_param(figure))
      end

      private

      def period_param
        period = params[:period].to_s
        raise Malformed, "period must be one of #{Analytics::PERIODS.keys.join(", ")}" unless Analytics::PERIODS.key?(period)

        period
      end

      # An IANA name PostgreSQL knows, so the database's cut of days is the
      # Mac's (FR-155).
      def time_zone_param
        zone = params[:time_zone].to_s
        raise Malformed, "time_zone must be an IANA time zone name" unless Analytics.time_zone?(zone)

        zone
      end

      # nil for All projects, :none for No project, or an id of this
      # workspace's project.
      def project_param(workspace_id)
        return nil unless params.key?(:project_id)

        value = params[:project_id].to_s
        return :none if value == "none"
        raise Malformed, "project_id must be a project's id or none" unless UUID.match?(value)
        raise NotFound, "No such project" unless Project.exists?(workspace_id: workspace_id, id: value.downcase)

        value.downcase
      end

      def figure_param
        return nil unless params.key?(:figure)

        figure = params[:figure].to_s
        raise Malformed, "figure must be one of #{Analytics::FIGURES.keys.join(", ")}" unless Analytics::FIGURES.key?(figure)

        figure
      end

      def value_param(figure)
        value = params.key?(:value) ? params[:value].to_s : nil
        raise Malformed, "value needs a figure" if value && figure.nil?
        return nil if figure.nil?

        message = Analytics.value_problem(figure, value)
        raise Malformed, message if message

        value
      end
    end
  end
end
