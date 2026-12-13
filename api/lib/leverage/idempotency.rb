require "digest"

module Leverage
  # Idempotency keys and the commands table (PRD L220, L486, L818; IF-4,
  # DB-34; milestone 2 plan IN-8, IN-9, IN-11). Every mutating call carries
  # a key; the commands row of (caller kind, caller id, key) holds the
  # request's hash and its outcome, a refusal included, and a repeat is
  # answered from it without running anything.
  module Idempotency
    # The same key with a different request: 422 key_reused (IF-3).
    class KeyReused < StandardError; end

    # IN-8: 1 to 128 characters of letters, digits, hyphens and underscores.
    KEY = /\A[A-Za-z0-9_-]{1,128}\z/

    module_function

    def valid_key?(key)
      key.is_a?(String) && KEY.match?(key)
    end

    # SHA-256 hex over the method, the path and the raw body bytes (IN-8):
    # not a canonical JSON form, because bodies carry decimal money that the
    # canonical form refuses. without: names top-level body fields left
    # out, so that an unsalted hash of a password is never stored (IN-9);
    # the body is then parsed and generated again without them.
    def request_hash(method:, path:, body:, without: [])
      bytes = body.to_s
      unless without.empty?
        parsed = JSON.parse(bytes)
        bytes = JSON.generate(parsed.except(*without)) if parsed.is_a?(Hash)
      end
      Digest::SHA256.hexdigest("#{method.to_s.upcase}\n#{path}\n#{bytes}")
    rescue JSON::ParserError
      Digest::SHA256.hexdigest("#{method.to_s.upcase}\n#{path}\n#{body}")
    end

    # The stored outcome of the request's key, or nil when the key is new.
    # Runs under the workspace lock, so a concurrent first call has either
    # committed its row or not started. Raises KeyReused when the row's hash
    # differs.
    def find(request, at: nil)
      return nil if request.by_app? || request.caller_id.nil?

      row = Command.find_by(caller_kind: request.caller_kind, caller_id: request.caller_id, key: request.key)
      return nil unless row
      raise KeyReused, "This key was used for another request" unless row.request_hash == request.request_hash

      outcome_of(row, at: at)
    end

    # Writes the commands row of a completed or refused command. once is
    # never stored: the row's check constraint also refuses any key named
    # token or ending in _token.
    def store(ctx, request, outcome)
      Command.create!(workspace_id: ctx.workspace.id, caller_kind: request.caller_kind, caller_id: ctx.caller_id,
        key: request.key, command: request.command, request_hash: request.request_hash, outcome: outcome.outcome.to_s,
        refusal: stored_refusal(outcome.refusal), result: receipt_result(request.command, outcome.result))
    end

    # A claim receipt keeps the ordered snapshot of comment IDs. The text
    # lives only on the comment rows that content deletion removes.
    def receipt_result(command, result)
      return result unless %w[claim claim_review].include?(command) && result&.dig("briefing", "comments")

      briefing = result.fetch("briefing")
      saved = briefing.merge("comments" => briefing.fetch("comments").pluck("id"))
      saved["tags"] = briefing.fetch("tags").map { |entry| entry.dig("tag", "id") } if briefing.key?("tags")
      # An earlier claim is no source of permission to run commands.
      if briefing["build_commands_enabled"]
        saved["build_commands"] = Digest::SHA256.hexdigest(JSON.generate(briefing.fetch("build_commands")))
      end
      result.merge("briefing" => saved)
    end

    def stored_refusal(refusal)
      return unless refusal

      fields = refusal.to_h
      fields["task_id"] = refusal.task_id if refusal.task_id
      fields
    end

    def forget_task_claims(task)
      receipts = completed_claims(task.workspace_id)
      receipts.where(command: "claim_job").where("result -> 'input' ->> 'task_id' = ?", task.id)
        .update_all("result = result - 'input'")
      receipts.where(command: "claim").where("result -> 'task' ->> 'id' = ?", task.id)
        .update_all("result = jsonb_build_object('task', jsonb_build_object('id', result -> 'task' -> 'id'))")
      receipts.where(command: "claim_review").where("result -> 'review' ->> 'task_id' = ?", task.id)
        .update_all("result = jsonb_build_object('review', jsonb_build_object('id', result -> 'review' -> 'id', " \
          "'task_id', result -> 'review' -> 'task_id'))")
    end

    # Older receipts lack the task ID. Prefer their pending transition
    # or a check event. Cached legacy failures may have neither, so clear
    # matching check text in the same workspace as the final fallback.
    def forget_task_refusals(task)
      Command.where(workspace_id: task.workspace_id, outcome: "refused")
        .where("refusal ->> 'code' = 'blocked_by_rule' AND refusal ->> 'reason' IS NOT NULL")
        .where(<<~SQL.squish, task_id: task.id)
          COALESCE(commands.refusal ->> 'task_id', (
            SELECT pending_transitions.task_id::text FROM pending_transitions
            WHERE pending_transitions.workspace_id = commands.workspace_id
              AND pending_transitions.requester_kind = commands.caller_kind
              AND pending_transitions.requester_id = commands.caller_id AND pending_transitions.command_key = commands.key
            ORDER BY pending_transitions.created_at DESC LIMIT 1
          ), (
            SELECT events.task_id::text FROM events
            WHERE events.workspace_id = commands.workspace_id AND events.type = 'check.finished'
              AND events.actor_kind = commands.caller_kind AND events.actor_id = commands.caller_id
              AND events.command_id = commands.key AND events.payload ->> 'rule_id' = commands.refusal ->> 'rule_id'
            ORDER BY events.seq DESC LIMIT 1
          ), (
            SELECT :task_id FROM rule_checks
            WHERE rule_checks.workspace_id = commands.workspace_id AND rule_checks.task_id = :task_id
              AND rule_checks.rule_id::text = commands.refusal ->> 'rule_id'
              AND rule_checks.reason = commands.refusal ->> 'reason'
            LIMIT 1
          )) = :task_id
        SQL
        .update_all("refusal = jsonb_set(refusal, '{reason}', 'null'::jsonb)")
    end

    def forget_project_claims(project)
      receipts = completed_claims(project.workspace_id)
      receipts.where(command: "claim_job")
        .where("result -> 'input' ->> 'project_id' = ?", project.id).update_all("result = result - 'input'")
      receipts.where(command: %w[claim claim_review]).where(
        "result -> 'briefing' -> 'brief' @> ?::jsonb", [ { project_id: project.id } ].to_json
      ).update_all("result = jsonb_set(result, '{briefing,brief}', '[]'::jsonb)")
    end

    def outcome_of(row, at: nil)
      result = row.result
      if row.outcome == "completed"
        return unavailable_claim unless claim_material_available?(row, at)

        result = claim_snapshot(row)
        return unavailable_claim if row.result && result.nil?
      end

      refusal = row.refusal && Transitions::Refusal.new(**row.refusal.symbolize_keys)
      Transitions::Outcome.new(outcome: row.outcome, result: result, refusal: refusal, once: nil)
    end

    def unavailable_claim = Transitions::Outcome.refused(Transitions::Refusal.new(code: "not_eligible"))

    def claim_snapshot(row)
      result = row.result
      return result unless result

      case row.command
      when "claim_job"
        result.merge("input" => JobInputs.current_task_text(result.fetch("kind"), result.fetch("input")))
      when "claim", "claim_review"
        result = with_build_commands(result, row.workspace_id)
        result = with_comment_snapshot(result, row.workspace_id)
        result = with_tag_material(result, row) if result.dig("briefing", "tags")
        contract = result.dig("briefing", "contract")
        return result unless contract&.key?("goal")

        summary = result["task"]
        # An earlier review receipt did not store a title. A later edit
        # cannot supply a title for the briefing's earlier contract.
        title = if summary
          summary.fetch("title")
        else
          Task.where(workspace_id: row.workspace_id, id: result.dig("review", "task_id"),
            contract_version: contract.fetch("contract_version")).pick(:title)
        end
        return unless title

        briefing = result.fetch("briefing").merge("contract" => TaskText.fold_previous_goal(contract.merge("title" => title)))
        folded = result.merge("briefing" => briefing)
        folded["task"] = TaskText.fold_previous_goal(summary) if summary
        folded
      else
        result
      end
    end

    def with_tag_material(result, row)
      briefing = result.fetch("briefing")
      ids = briefing.fetch("tags")
      entries = []
      if ids.any?
        task = Task.find_by!(id: work_claim_task_id(result), workspace_id: row.workspace_id)
        held = if row.command == "claim_review"
          Review.where(workspace_id: row.workspace_id, task_id: task.id, id: result.dig("review", "id"),
            reviewer_seat_id: row.caller_id, verdict: nil).where(Reads::NextItem::LIVE).exists?
        else
          Reads::NextItem.held_tasks(Seat.find(row.caller_id)).exists?(id: task.id)
        end
        if held
          current = Reads::TaskTags.new(row.workspace_id, [ task ]).briefing(task).index_by { |tag| tag.dig("tag", "id") }
          entries = ids.filter_map { |id| current[id] }
        end
      end
      result.merge("briefing" => briefing.merge("tags" => entries))
    end

    # Resolve the digest against the task's current project. Never restore
    # commands after revocation. Keep the original briefing hash so a stale
    # acknowledgement still requires a fresh briefing. Old receipts are off.
    def with_build_commands(result, workspace_id)
      briefing = result["briefing"]
      return result unless briefing

      if briefing["build_commands_enabled"] && BuildCommands.enabled?
        project_id = Task.where(workspace_id: workspace_id, id: work_claim_task_id(result)).pick(:project_id)
        commands = Project.where(workspace_id: workspace_id, id: project_id).pick(:build_commands) || []
        if Digest::SHA256.hexdigest(JSON.generate(commands)) == briefing["build_commands"]
          return result.merge("briefing" => briefing.merge("build_commands" => commands))
        end
      end
      result.merge("briefing" => briefing.merge("build_commands_enabled" => false, "build_commands" => []))
    end

    def with_comment_snapshot(result, workspace_id)
      briefing = result["briefing"]
      return result unless briefing

      ids = briefing.fetch("comments", [])
      comments = if ids.empty?
        {}
      else
        Comment.with_content.where(workspace_id: workspace_id, task_id: work_claim_task_id(result), id: ids).index_by(&:id)
      end
      snapshot = ids.filter_map { |id| Comments.shape(comments[id]) if comments.key?(id) }
      result.merge("briefing" => briefing.merge("comments" => snapshot))
    end

    def claim_material_available?(row, at)
      return !work_claim_deleted?(row) if %w[claim claim_review].include?(row.command)
      return true unless row.command == "claim_job"
      return false unless row.result&.key?("input")

      seat = Seat.find_by(id: row.caller_id, workspace_id: row.workspace_id)
      job = Job.find_by(id: row.result["job_id"], workspace_id: row.workspace_id)
      return false unless job && Jobs.claim_material_available?(job, seat, at: at || WorkspaceLock.clock)

      Task.where(workspace_id: row.workspace_id, id: job.task_id, project_id: row.result.dig("input", "project_id")).exists?
    end

    def work_claim_deleted?(row)
      task_id = work_claim_task_id(row.result)
      task_id && Task.where(workspace_id: row.workspace_id, id: task_id).where.not(content_deleted_at: nil).exists?
    end

    def work_claim_task_id(result) = result&.dig("task", "id") || result&.dig("review", "task_id")

    def completed_claims(workspace_id)
      Command.where(workspace_id: workspace_id, caller_kind: "seat", outcome: "completed")
    end

    private_class_method :unavailable_claim, :claim_snapshot, :with_build_commands, :with_tag_material, :with_comment_snapshot, :claim_material_available?,
      :work_claim_deleted?, :work_claim_task_id, :completed_claims
  end
end
