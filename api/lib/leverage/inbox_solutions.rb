module Leverage
  # The same options are used for the owner read, recommendation material
  # and a pick's validation under the workspace lock (FR-137 to FR-141).
  class InboxSolutions
    def self.definition(kind)
      Contract.needs_you.fetch("items").find { |entry| entry.fetch("item") == kind } ||
        raise(KeyError, "No Needs you choices for #{kind}")
    end

    def self.choice_ids(kind)
      definition(kind).fetch("choices").pluck("choice")
    end

    def self.options(item)
      new(item.workspace_id, [ item ]).options(item)
    end

    # The image recorded by the helper identifies the owner's approval (FR-176).
    def self.deploy_approval?(item)
      item.kind == "approval" && Action.exists?(workspace_id: item.workspace_id, task_id: item.about_id,
        id: item.facts["action_id"], kind: HostedApps::DEPLOY)
    end

    # An approval only the owner gives: Deploy a live app (FR-176) or an
    # action an agent added (FR-212). No recommendation is asked for or
    # shown on its item (FR-139).
    def self.owner_only_approval?(item)
      return deploy_approval?(item) unless AgentActions.columns?

      item.kind == "approval" && Action.where(workspace_id: item.workspace_id, task_id: item.about_id, id: item.facts["action_id"])
        .where("kind = ? OR added_by_seat_id IS NOT NULL", HostedApps::DEPLOY).exists?
    end

    # FR-212: the solution no recommendation may name. Overriding the failed
    # check that stopped an action an agent added only clears that check;
    # the owner's own approval follows, and no agent's advice leads to it.
    def self.unrecommended_choice(item)
      return unless item.kind == "stopped_action" && AgentActions.columns?

      "override_once" if Action.where(workspace_id: item.workspace_id, task_id: item.about_id, id: item.facts["action_id"])
        .where.not(added_by_seat_id: nil).exists?
    end

    def self.navigation(workspace_id, item_id, revision, choice)
      item = InboxItem.find_by(id: item_id, workspace_id: workspace_id) || raise(Transitions::NotFound, "No such item")
      return unless item.state == "open" && item.revision == revision && !item.content_deleted_at

      case choice
      when "open_agents"
        { screen: "agents" } if options(item).any? { |option| option.fetch(:choice) == choice }
      when "open_task"
        # FR-141 shows Open task above every task item's numbered choices.
        { screen: "task", task_id: item.about_id } if item.about_kind == "task"
      end
    end

    def initialize(workspace_id, items)
      @workspace_id = workspace_id
      @tasks = lookup(Task, items.filter_map { |i| i.about_id if i.about_kind == "task" })
      recovering = items.filter_map { |i| i.about_id if i.kind == "deploy_failed" && i.facts["cause"] == HostedApps::IMAGE_UNAVAILABLE }
      @blocked_rework = HostedApps.image_rework_blockers(workspace_id, recovering).distinct.pluck(:task_id).to_set
      @projects = lookup(Project, @tasks.values.map(&:project_id) + items.filter_map { |i| i.about_id if i.about_kind == "project" })
      @questions = lookup(Question, items.map { |i| i.facts["question_id"] })
      @access = AccessRequest.where(workspace_id: workspace_id, hold_id: items.filter_map { |i| i.hold_id if i.kind == "access_request" })
        .index_by(&:hold_id)
      @latest_responses = AccessResponse.where(workspace_id: workspace_id, access_request_id: @access.values.map(&:id))
        .where.not(text: nil).select("DISTINCT ON (access_request_id) access_responses.*")
        .order(:access_request_id, created_at: :desc, id: :desc).index_by(&:access_request_id)
      @checks = lookup(RuleCheck, items.map { |i| i.facts["rule_check_id"] })
      @checkers = RuleCheckAttempt.where(workspace_id: workspace_id, rule_check_id: @checks.keys)
        .select("DISTINCT ON (rule_check_id) rule_check_id, checker_seat_id")
        .order(:rule_check_id, attempt_number: :desc).to_h { |attempt| [ attempt.rule_check_id, attempt.checker_seat_id ] }
      @actions = lookup(Action, items.flat_map { |i| Array(i.facts["action_id"] || i.facts["action_ids"]) })
      seat_ids = items.flat_map { |i| [ i.facts["seat_id"], i.facts["asking_seat_id"] ] }
      seat_ids.concat(@tasks.values.flat_map { |t| [ t.holder_seat_id, t.builder_seat_id ] })
      seat_ids.concat(@questions.values.map(&:asking_seat_id)).concat(@access.values.map(&:asking_seat_id))
      @agents = lookup(Seat, seat_ids + @checkers.values)
      @action_started = items.filter_map { |i| i.about_id if i.kind == "stopped_action" }.uniq.to_h do |id|
        [ id, Actions.any_started?(@tasks.fetch(id)) ]
      end
      mention_ids = items.flat_map { |item| Array(item.facts["mention_ids"]) }
      @mentions = lookup(Mention, mention_ids).select { |_id, mention| !mention.closed_at && !mention.seat_id }
      @mention_chats = lookup(ChatMessage, @mentions.values.map(&:source_chat_message_id))
      @mention_comments = lookup(Comment, @mentions.values.map(&:source_comment_id))
      @notes = InboxNote.where(workspace_id: workspace_id, inbox_item_id: items.filter_map { |i| i.id unless i.about_kind == "task" })
        .where.not(text: nil).order(:created_at, :id).group_by(&:inbox_item_id)
    end

    def fields(item, detail: nil)
      task = @tasks[item.about_id]
      question = @questions[item.facts["question_id"]]
      request = @access[item.hold_id]
      action = @actions[item.facts["action_id"] || Array(item.facts["action_ids"]).first]
      check = @checks[item.facts["rule_check_id"]]
      tried = question&.text || action&.description || check&.reason || detail
      checker = @checkers[check.id] if check && !action
      agent_id = request&.asking_seat_id || question&.asking_seat_id || item.facts["seat_id"] || checker ||
        task&.holder_seat_id || task&.builder_seat_id
      solutions = options(item)
      recommendation = solutions.find { |option| option.fetch(:recommended) }&.fetch(:choice)
      attributes = { revision: item.revision, solutions: solutions, recommended_choice: recommendation,
        recommendation_reason: recommendation && item.recommendation_reason, suggested_value: recommendation && item.suggested_value,
        notes: @notes.fetch(item.id, []).map { |note| self.class.note(note) }, tried: tried,
        needed: question&.text || (detail if request), task_title: task&.title, project_name: @projects[task&.project_id]&.name,
        agent_name: @agents[agent_id]&.name }
      attributes[:mentions] = mention_entries(item) if item.kind == OwnerMentionGroups::KIND
      attributes[:choices] = attributes.fetch(:solutions).pluck(:choice) if item.kind == HostedApps::CHANGE_FAILED
      if request
        latest = @latest_responses[request.id]
        attributes[:latest_response] = Reads::Shapes.access_response(latest) if latest
        attributes[:facts] = item.facts.merge("access_request_id" => request.id, "asking_seat_id" => request.asking_seat_id)
      end
      attributes
    end

    def self.note(row)
      { id: row.id, inbox_item_id: row.inbox_item_id, text: row.text, created_at: Reads::Shapes.time(row.created_at) }
    end

    # A suggestion is optional. An explicit limit must be representable by
    # the editor and increase the current limit enough to cover actual spend.
    def valid_suggested_limit?(item, choice, values)
      case choice
      when "raise_cap"
        key = "budget_cap"
        subject = @tasks[item.about_id]
      when "change_budget"
        key = "budget"
        subject = @projects[item.about_id]
      else
        return true
      end
      return true unless values&.key?(key)

      value = values.fetch(key)
      limit = subject && subject[key]
      return false unless limit && value.is_a?(Numeric)

      amount = BigDecimal(value.to_s)
      amount == amount.round(6) && amount > limit && amount > subject.spent
    end

    def options(item, recommendation: current_recommendation(item))
      # Older workspaces can retain an open budget item after project erasure.
      return [] if item.content_deleted_at || (item.about_kind == "project" && @projects[item.about_id]&.content_deleted_at)

      definition = self.class.definition(item.kind)
      choices = definition.fetch("choices")
      entries = case item.kind
      when "question_passed_on" then question_options(item, definition)
      when "access_request" then access_options(item, definition)
      when OwnerMentionGroups::KIND
        mention_entries(item).flat_map do |entry|
          choices.filter_map do |choice|
            name = choice.fetch("choice")
            next if name == "other" || (name == "reply" && !mention_reply_available?(item))

            option(name, choice.fetch("solution"), "mention_id" => entry.fetch(:mention_id))
          end
        end
      else
        choices.filter_map do |entry|
          choice = entry.fetch("choice")
          next if choice == "other" || !available?(item, choice)

          if (action = deploy_approval(item))
            digest = action.image_digest
            next unless digest.present?

            next option(choice, entry.fetch("deploy_solution").sub("{image_digest}", digest), "image_digest" => digest)
          end
          values = recommendation == choice ? item.suggested_value.to_h : {}
          option(choice, wording(entry, values), values)
        end
      end
      recommended = entries.find do |entry|
        entry[:choice] == recommendation &&
          (item.kind != "question_passed_on" || entry[:shown_values] == item.suggested_value)
      end
      recommended&.merge!(recommended: true, reason: item.recommendation_reason)
      other = choices.find { |entry| entry.fetch("choice") == "other" }
      entries << option("other", other.fetch("solution")) if other
      entries
    end

    private

    def deploy_approval(item)
      action = @actions[item.facts["action_id"]]
      action if item.kind == "approval" && HostedApps.deploy?(action)
    end

    def owner_only_approval(item)
      item.kind == "approval" && AgentActions.owner_only?(@actions[item.facts["action_id"]])
    end

    def unrecommended_choice(item)
      "override_once" if item.kind == "stopped_action" && AgentActions.agent_added?(@actions[item.facts["action_id"]])
    end

    def current_recommendation(item)
      choice = item.recommended_choice
      return unless choice && item.about_kind == "task" && !item.content_deleted_at && !owner_only_approval(item)
      return if choice == unrecommended_choice(item)
      return unless available?(item, choice) && valid_suggested_limit?(item, choice, item.suggested_value)

      choice
    end

    def lookup(model, ids)
      model.where(workspace_id: @workspace_id, id: ids.compact.uniq).index_by(&:id)
    end

    def option(choice, text, values = {})
      { choice: choice, text: text, shown_values: values, recommended: false, reason: nil }
    end

    def question_options(item, definition)
      question = @questions[item.facts["question_id"]]
      return [] unless question && !item.content_deleted_at
      if question.solutions.present?
        return question.solutions.map { |s| option("answer", s.fetch("text"), "answer" => s.fetch("text")) }
      end
      return [] if question.assumption.blank?

      [ option("answer", definition.fetch("solution_fallback").sub("{assumption}") { question.assumption }, "answer" => question.assumption) ]
    end

    def access_options(item, definition)
      choices = @access[item.hold_id]&.solutions || [ { "text" => definition.fetch("solution_fallback"), "settles" => true } ]
      entries = choices.map { |s| option(s.fetch("settles") ? "mark_access_granted" : "save_response", s.fetch("text"), s.slice("text", "settles")) }
      cancel = definition.fetch("choices").find { |entry| entry.fetch("choice") == "cancel" }
      entries << option("cancel", cancel.fetch("solution"))
    end

    def mention_reply_available?(item)
      sender = @agents[item.about_id]
      sender&.enabled && !sender.removed_at
    end

    def mention_entries(item)
      item.facts.fetch("mention_ids").filter_map do |id|
        mention = @mentions[id]
        next unless mention && mention.author_seat_id == item.about_id

        comment = @mention_comments[mention.source_comment_id]
        source = comment || @mention_chats[mention.source_chat_message_id]
        next unless source&.text

        { mention_id: id, source: comment ? "task" : "chat", source_id: source.id, task_id: mention.task_id,
          text: source.text, opened_at: Reads::Shapes.time(mention.opened_at) }
      end
    end

    def available?(item, choice)
      return false unless item.choices.include?(choice)
      if choice == "try_again" && item.kind == HostedApps::CHANGE_FAILED
        action = @actions[item.facts["action_id"]]
        return item.facts["change"] == "remove" && HostedApps.app_guard(action) == "teardown_failed"
      end
      if choice == "offer_again"
        agent = @agents[@tasks[item.about_id]&.builder_seat_id]
        return agent && agent.enabled && !agent.removed_at && Roles.roles_acting_as("builder").include?(agent.role)
      end
      if choice == "return_for_rework" && item.kind == "deploy_failed"
        return item.facts["cause"] == HostedApps::IMAGE_UNAVAILABLE && !@blocked_rework.include?(item.about_id)
      end
      return !item.facts["any_action_started"] && !@action_started[item.about_id] if choice == "return_for_rework"

      true
    end

    def wording(entry, values)
      word = entry.fetch("solution")
      %w[budget budget_cap].each do |key|
        next unless word.include?("{#{key}}")

        value = values[key]
        return word.sub(/ to \{\w+\}/, "") if value.nil?

        amount = BigDecimal(value.to_s).to_s("F").sub(/\.0\z/, "")
        return word.sub("{#{key}}", "$#{amount}")
      end
      word
    end
  end
end
