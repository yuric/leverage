module Leverage
  # Owner actions keep their original endpoint, permissions, confirmation
  # and idempotency key. A binding additionally proves that the endpoint
  # and its target still implement the option shown on this item.
  module SolutionBinding
    module_function

    def valid?(ctx)
      request = ctx.request
      binding = request.params["binding"]
      return true unless binding
      return false unless request.caller_kind == "owner"

      item = InboxItem.find_by(id: binding["item_id"], workspace_id: ctx.workspace.id)
      return false unless item && item.state == "open" && item.revision == binding["revision"]

      choice = binding.fetch("choice")
      entry = InboxSolutions.definition(item.kind).fetch("choices").find { |option| option.fetch("choice") == choice }
      return false unless entry
      operations = entry.values_at("operation_id", "settle_operation_id").compact
      operation = operations.find do |id|
        Contract.registry.fetch("operations").find { |op| op.fetch("operation_id") == id }&.fetch("commands")&.first == request.command
      end
      return false unless operation && correct_target?(operation, item, request.params)

      InboxSolutions.options(item).any? do |option|
        choice == option[:choice] && values_match?(option, binding.fetch("shown_values"), request.params, entry, operation)
      end
    end

    def correct_target?(operation, item, params)
      id = params["id"]
      case operation
      when "connect_seat" then id.nil?
      when "add_inbox_note" then id == item.id && item.about_kind != "task"
      when "answer_question" then id == item.facts["question_id"]
      when "approve_action", "stop_action", "waive_action", "mark_action_done", "retry_build", "retry_deploy", "remove_app"
        [ item.facts["action_id"], *item.facts["action_ids"] ].compact.include?(id)
      when "rerun_check", "override_check" then id == item.facts["rule_check_id"]
      when "disable_rule" then id == item.facts["rule_id"]
      when "sign_in_again", "verify_credential", "remove_credential" then id == item.credential_id
      when "grant_access", "save_access_response"
        rid = params[operation == "grant_access" ? "access_request_id" : "rid"]
        request_id = item.facts["access_request_id"] || AccessRequest.where(workspace_id: item.workspace_id, hold_id: item.hold_id).pick(:id)
        id == item.about_id && rid.present? && rid == request_id
      when "reply_to_agent_mention", "dismiss_agent_mention" then Array(item.facts["mention_ids"]).include?(id)
      else id == item.about_id
      end
    end

    def values_match?(option, shown, params, entry, operation)
      preset = option.fetch(:shown_values)
      return false unless preset.all? { |key, value| shown.key?(key) && shown[key] == value }
      # Fixed question/access sentences run exactly the option shown. An
      # editor may change a suggested cap or fill a value the option lacks.
      case option.fetch(:choice)
      when "other"
        return false unless shown.keys.sort == entry.fetch("values").sort
      # The option binds the advertised amount. The editor sends the owner's
      # entered amount separately, even when the original field was empty.
      when "reply", "dismiss" then return shown == preset && params["id"] == shown["mention_id"]
      when "raise_cap", "change_budget", "approve", "stop" then return shown == preset
      when "answer" then return shown == preset && params["answer"] == preset["answer"]
      when "mark_access_granted" then return shown == preset && params["note"] == preset["text"]
      when "save_response" then return shown == preset && params["text"] == preset["text"]
      end
      (shown.keys - preset.keys).all? do |key|
        next false unless entry.fetch("values").include?(key)

        actual = case key
        when "settles" then operation == "grant_access"
        when "text" then operation == "grant_access" ? params["note"] : params["text"]
        when "agent", "contract" then params.except("id", "binding")
        else params[key]
        end
        shown[key] == actual
      end
    end
  end
end
