module Leverage
  module Rules
    # Whether a rule version's fixed scope covers a task (PRD L334, L364;
    # plan RC-44; milestone 4 plan §2.1 rule 3). The server decides it at no
    # cost; "let the checker decide" goes to the checker, in the same job
    # (L366). It reads only.
    #
    #   all_tasks        every task
    #   named_projects   a task of one of the projects named (scope_values);
    #                    never a task with no project (RC-44)
    #   action_kinds     at action.requested, the action being checked;
    #                    at task.before_ready, the proposed actions;
    #                    otherwise, the task's actions still in its contract
    #   checker_decides  the checker decides (a model rule); an app rule
    #                    cannot carry it (RD-6) and is treated as covering
    #
    module Scope
      # The shipped rule "Every task needs specific details".
      SPECIFIC_DETAILS = "specific_details".freeze
      # The shipped task.before_ready gates exempted for an owner's prompt-only
      # contract (no build criteria) when the task was not created by a seat.
      PROMPT_ONLY_EXEMPT_KEYS = %w[acceptance_criteria specific_details].freeze
      # The action states in which a task no longer ends in that action.
      GONE = %w[waived revoked].freeze

      module_function

      # inputs - the request's hashed inputs, or nil for a briefing.
      #
      # Returns :covers, :checker_decides or :not_covered.
      def coverage(version, task, inputs = nil, project_id: task&.project_id, contract_actions: nil,
        requester_kind: nil)
        return :not_covered if deploy_approval?(version, inputs) ||
          unedited_gallery_prompt?(version, task, inputs) ||
          owner_prompt_only_ready?(version, task, inputs, requester_kind)

        values = Array(version.scope_values)
        case version.scope_kind
        when "all_tasks" then :covers
        when "checker_decides" then version.checker == "model" ? :checker_decides : :covers
        when "named_projects" then project_id && values.include?(project_id) ? :covers : :not_covered
        when "action_kinds"
          kinds = contract_actions || action_kinds(version.hook, task, inputs)
          (kinds & values).empty? ? :not_covered : :covers
        else raise ArgumentError, "unknown scope #{version.scope_kind.inspect}"
        end
      end

      def covers?(version, task, inputs = nil, **context)
        coverage(version, task, inputs, **context) != :not_covered
      end

      # Batch the current contracted action kinds for reads of claim/cost rules.
      def contract_actions(workspace_id, task_ids)
        Action.where(workspace_id: workspace_id, task_id: task_ids).where.not(state: GONE).distinct
          .pluck(:task_id, :kind).each_with_object({}) { |(id, kind), kinds| (kinds[id] ||= []) << kind }
      end

      def action_kinds(hook, task, inputs)
        return [ inputs["action_kind"] ] if hook == "action.requested" && inputs
        return Array(inputs["actions"]).map { |action| action["kind"] } if hook == "task.before_ready" && inputs
        return [] unless task

        Action.where(workspace_id: task.workspace_id, task_id: task.id).where.not(state: GONE).pluck(:kind)
      end

      # FR-176: the approval policy never runs for Deploy a live app, which
      # always waits for the owner.
      def deploy_approval?(version, inputs)
        version.hook == "action.requested" && version.kind == "policy" && inputs.is_a?(Hash) &&
          inputs["action_kind"] == HostedApps::DEPLOY
      end

      # FR-038: "Every task needs specific details" does not judge a gallery
      # task's contract while it is the catalog entry's own, unedited; the
      # catalog's prompts are written to pass it (the owner's answer of
      # 2026-12-03).
      def unedited_gallery_prompt?(version, task, inputs)
        version.key == SPECIFIC_DETAILS && version.hook == "task.before_ready" && inputs.is_a?(Hash) &&
          task&.imaginarium_entry_id.present? &&
          ImaginariumCatalog.unedited_prompt?(task.imaginarium_catalog_version, task.imaginarium_entry_id,
            title: inputs["title"], details: inputs["details"], criteria: inputs["criteria"])
      end

      # Option B: an owner's prompt-only contract (no build criteria) is
      # exempt from the shipped acceptance-criteria and specific-details gates
      # unless the task itself was created by a seat.
      def owner_prompt_only_ready?(version, task, inputs, requester_kind)
        return false unless version.hook == "task.before_ready" && version.origin == "shipped" &&
          PROMPT_ONLY_EXEMPT_KEYS.include?(version.key)
        return false unless requester_kind == "owner" && inputs.is_a?(Hash)
        no_build = Array(inputs["criteria"]).none? { |criterion| criterion.is_a?(Hash) && criterion["kind"] == "build" }
        return false unless no_build

        !!(task && !Event.exists?(workspace_id: task.workspace_id, task_id: task.id, type: "task.created",
          actor_kind: "seat"))
      end

      private_class_method :action_kinds, :deploy_approval?, :owner_prompt_only_ready?, :unedited_gallery_prompt?
    end
  end
end
