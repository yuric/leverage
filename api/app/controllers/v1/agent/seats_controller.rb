module V1
  module Agent
    class SeatsController < BaseController
      def declare_capabilities = run("declare_capabilities", "declare_capabilities")
      def report_model = run("report_model", "change_seat")
    end
  end
end
