module V1
  module Agent
    class MentionsController < BaseController
      def start = run("start_mention", "start_mention", ids: [ :id ])
      def reply = run("reply_to_mention", "reply_to_mention", ids: [ :id ])
      def cost = run("report_mention_cost", "report_mention_cost", ids: [ :id ])
      def fail_attempt = run("fail_mention", "fail_mention", ids: [ :id ])

      def show
        material = Leverage::Reads::MentionMaterial.call(current_seat, uuid_param!(:id), uuid_query!(:attempt))
        return render json: material.to_h, status: :conflict if material.is_a?(Leverage::Transitions::Refusal)

        render json: material
      end
    end
  end
end
