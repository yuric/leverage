module V1
  module Owner
    # GET /v1/owner/inbox (list_inbox; milestone 3 plan HE-37, HE-40): the
    # open Needs you items, each with the seq of its inbox.opened. after_seq
    # and wait are checked here; a value outside the contract's range is 400
    # malformed.
    class InboxController < ApplicationController
      include AuthenticatesOwner
      include RunsCommands

      def index
        page = Leverage::Reads::Inbox.call(current_caller.workspace_id, after_seq: integer(:after_seq, 0, 0..),
          wait: integer(:wait, 0, 0..30)) do
          ActiveRecord::Base.uncached { authenticate!(:owner) } if Leverage::HostedAccount::HOSTED
        end
        render json: page
      end

      def add_note
        run_command("add_inbox_note", params: checked_body("add_inbox_note").merge("id" => uuid_param!(:id)))
      end

      def navigation
        choice = params[:choice]
        raise Malformed, "Name an inbox navigation choice" unless %w[open_agents open_task].include?(choice)
        raise Malformed, "Name the item revision" unless params.key?(:revision)

        workspace_id = current_caller.workspace_id
        item_id = uuid_param!(:id)
        revision = integer(:revision, nil, 1..)
        result = Leverage::Reads::Snapshot.call(workspace_id) do
          Leverage::InboxSolutions.navigation(workspace_id, item_id, revision, choice)
        end
        return render json: result if result

        render json: Leverage::Transitions::Refusal.new(code: "invalid_state").to_h, status: :conflict
      end

      private

      # A whole number inside the range, or the default when the query has none.
      def integer(name, default, range)
        return default unless params.key?(name)

        value = Integer(params[name].to_s, 10, exception: false)
        raise Malformed, "#{name} must be a whole number from #{range.begin} to #{range.end || "any size"}" unless value && range.cover?(value)

        value
      end
    end
  end
end
