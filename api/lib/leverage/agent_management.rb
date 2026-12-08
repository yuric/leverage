require "json_schemer"

module Leverage
  # Agents that manage agents (PRD FR-207 to FR-209; ADR 0042, as amended
  # by the owner on 2026-12-08). A seat with Manage agents may connect,
  # change, pause, resume and remove the agents it added, within its
  # limits, through the owner's own commands run with the seat as actor:
  # this module holds the switch, the limits, the added refusals of those
  # commands, and the two judging rules every claim and every verdict or
  # result reads.
  #
  # Manage agents is on by default (grant): a seat whose stored value is
  # null has the default limits, derived when they are read, so nothing
  # is written for a seat that never had a setting. The owner's off is
  # stored as false and wins; the owner's limits are stored as they are.
  # A seat another seat added never has the default: only the owner gives
  # it Manage agents.
  #
  # Everything here sits behind the server's kill switch
  # LEVERAGE_AGENT_MANAGEMENT_ENABLED, on unless it is exactly "false". The
  # operator sets it; no app, owner or agent call does. While it is off the
  # agent calls answer 404 as paths that do not exist, the owner's Manage
  # agents field is 422 invalid, even as null, with the message the body's
  # schema gave an unknown field before it existed, and no read carries a
  # new field. (A seat's command that reached the transition function some
  # other way would be refused forbidden; no route gives it one.) The two judging rules still
  # apply to seats a seat added while it was on (grants stored then stay,
  # unused): with no such seat in a workspace they change nothing.
  module AgentManagement
    SWITCH = "LEVERAGE_AGENT_MANAGEMENT_ENABLED".freeze

    # The owner's commands a seat with Manage agents may run on its own
    # agents (FR-208, FR-209).
    COMMANDS = %w[connect_seat change_seat pause_seat resume_seat remove_seat issue_landing_prompt].freeze

    # The roles a seat may give an agent: Builder or General, never a
    # judging role (ADR 0042 item 2). Whatever its role, an agent a seat
    # added only builds (item 6).
    ROLES = %w[builder general].freeze
    MOST_AT_ONCE = (1..10)
    # The default limits' most agents at once (owner, 2026-12-08).
    DEFAULT_MOST_AT_ONCE = 3
    WINDOW = 60.minutes

    # The jobs that judge a task's work: the lineage rule keeps a seat from
    # them (FR-208). A contract draft judges nothing; only the build-only
    # rule keeps an added agent from it.
    JUDGING_JOBS = %w[rule_check question approval propose_solutions].freeze

    # The commands whose text the server refuses when it holds a token
    # (FR-209): transcript entries, comments, chat messages, mention
    # replies, task text, evidence, work references, verdict notes, job
    # results and a seat's name, at Connect and at Change.
    TEXT_COMMANDS = %w[
      connect_seat change_seat record_transcript add_comment post_chat_message reply_to_mention reply_to_agent_mention
      add_task complete_contract edit_contract promote pass_criterion submit resolve_tag downgrade_tag ask_question
      request_access save_access_response add_inbox_note pass_review fail_review submit_job_result
    ].freeze

    TOKEN = LEVERAGE_TOKEN_IN_TEXT

    module_function

    # On unless the operator sets the switch to exactly "false" (owner,
    # 2026-12-08): unset, empty or any other value is on.
    def enabled? = ENV.fetch(SWITCH, nil) != "false"

    # What Http::RequestSchema answered for a body with this field before
    # the field existed, made by the same validator: while the switch is off
    # the owner's Manage agents field and the plan count get exactly that.
    def unknown_field(name)
      error = JSONSchemer.schema({ "type" => "object", "additionalProperties" => false }).validate({ name => nil }).first
      "The body does not match the contract: #{error.fetch("data_pointer")} #{error.fetch("error")}"
    end

    # The providers an agent that connects on its own may name in the
    # limits (the interface schema's ManageAgents), in that order.
    def own_providers
      @own_providers ||= Contract.openapi.dig("components", "schemas", "ManageAgents", "properties", "providers",
        "items", "enum").freeze
    end

    # --- the grant -------------------------------------------------------------

    # Whether a seat added this one: such an agent only builds.
    # A walk on an earlier schema (the backup tests' beta.8) has no column.
    def added?(seat) = seat&.has_attribute?(:added_by_seat_id) && seat.added_by_seat_id.present?

    # Whether the seats table has the column: false on an earlier schema.
    def links? = Seat.column_names.include?("added_by_seat_id")

    # The seats of a relation that no seat added.
    def not_added(seats) = links? ? seats.where(added_by_seat_id: nil) : seats

    # The seat's limits while the switch is on and it has Manage agents,
    # else nil (FR-207). The stored value decides: the owner's limits as
    # stored; false, the owner's off, which wins over the default; null,
    # the default limits, except for a seat another seat added, which never
    # has the default, so that no chain of seats grows past what the owner
    # gave (ADR 0042 item 3).
    def limits(seat)
      return unless enabled? && seat&.has_attribute?(:manage_agents)

      stored = seat.manage_agents
      if stored.is_a?(Hash)
        ids = stored.fetch("credential_ids", [])
        if ids.any?
          existing = Credential.where(workspace_id: seat.workspace_id, id: ids).pluck(:id).to_set
          ids = ids.select { |id| existing.include?(id) }
        end
        return stored.merge("credential_ids" => ids)
      end
      return if stored == false || added?(seat)

      default_limits(seat)
    end

    # The default limits (owner, 2026-12-08), read each time: Builder and
    # General; the credentials the seat itself may run on (its candidates,
    # none for a seat that connects on its own); any provider for an agent
    # that connects on its own; and 3 agents at once.
    def default_limits(seat)
      credentials = Candidates.for(seat).map(&:id)
      { "roles" => ROLES.dup, "credential_ids" => credentials, "providers" => own_providers.dup,
        "most_at_once" => DEFAULT_MOST_AT_ONCE }
    end

    # The credential ids an added agent may run on or hand off to: its own
    # credential plus any credential currently allowed by its adder's active
    # grant (when the adder still exists and is not removed). Returns nil
    # for seats not added by another seat (no extra restriction).
    def allowed_credential_ids(seat)
      return unless added?(seat)

      allowed = [ seat.credential_id ].compact
      adder = Seat.find_by(id: seat.added_by_seat_id, workspace_id: seat.workspace_id, removed_at: nil)
      grant = adder && limits(adder)
      allowed |= grant.fetch("credential_ids", []) if grant
      allowed
    end

    # Removes a deleted credential's id from every seat's stored custom
    # manage_agents limits in the workspace so editing those limits later
    # does not fail validation with an unknown credential id.
    def scrub_removed_credential(workspace_id, credential_id)
      return unless Seat.column_names.include?("manage_agents")

      Seat.where(workspace_id: workspace_id).where("jsonb_typeof(manage_agents) = 'object'").find_each do |seat|
        ids = seat.manage_agents["credential_ids"]
        next unless ids.is_a?(Array) && ids.include?(credential_id)

        seat.update!(manage_agents: seat.manage_agents.merge("credential_ids" => ids - [ credential_id ]))
      end
    end

    # Whether the request is a seat's call of FR-208 or FR-209: one of the
    # owner's seat commands sent by a seat. report_model also runs
    # change_seat as a seat, about itself, and names no agent.
    def manager_call?(request)
      request.caller_kind == "seat" && COMMANDS.include?(request.command) &&
        (request.command != "change_seat" || request.params.key?("id"))
    end

    # The calling seat of a manager call, or nil for another request.
    def manager(ctx)
      return unless manager_call?(ctx.request)

      Seat.find_by(id: ctx.request.caller_id, workspace_id: ctx.workspace.id) || raise(Transitions::NotFound, "No such seat")
    end

    # forbidden for a seat that is disabled, paused or removed, or has no
    # Manage agents (FR-207), and, as a second guard behind the routes'
    # 404, while the switch is off; else nil.
    def call_refusal(seat)
      usable = enabled? && seat.enabled && !seat.paused && seat.removed_at.nil? && limits(seat).present?
      "forbidden" unless usable
    end

    # The agent the manager added, not removed: any other seat, the manager
    # itself included, answers 404 as a seat that does not exist (FR-208).
    def own_agent!(ctx, manager, id)
      agent = Seat.find_by(id: id, workspace_id: ctx.workspace.id, added_by_seat_id: manager.id, removed_at: nil)
      agent || raise(Transitions::NotFound, "No such seat")
    end

    # The seat a seat command names, as [refusal, seat]: for a seat's call,
    # its refusal or its own agent; for the owner's, any seat not removed.
    def target(ctx)
      id = ctx.request.params["id"]
      seat = manager(ctx)
      return [ nil, Seat.find_by(id: id, workspace_id: ctx.workspace.id, removed_at: nil) || raise(Transitions::NotFound, "No such seat") ] unless seat

      refusal = call_refusal(seat)
      refusal ? [ refusal, nil ] : [ nil, own_agent!(ctx, seat, id) ]
    end

    # The owner's Manage agents value from a Connect or Change body: false
    # for off (null in the body), which is stored and wins over the
    # default, else the limits, stored with their keys in a fixed order.
    # 422 invalid while the switch is off, or for a credential outside
    # Credentials. The body's schema has checked the shape. While the
    # switch is off the field is refused even as null, with the message the
    # body's schema gave an unknown field before Manage agents existed.
    def owner_value(ctx, value)
      raise Transitions::Invalid, unknown_field("manage_agents") unless enabled?
      return false if value.nil?

      ids = value.fetch("credential_ids")
      known = Credential.where(workspace_id: ctx.workspace.id, id: ids).count
      raise Transitions::Invalid, "Manage agents names a credential that is not in Credentials." unless known == ids.size

      most = value.fetch("most_at_once")
      raise Transitions::Invalid, "Manage agents allows from 1 to 10 agents at once." unless MOST_AT_ONCE.cover?(most)
      raise Transitions::Invalid, "Manage agents gives Builder or General only." unless (value.fetch("roles") - ROLES).empty?

      { "roles" => value.fetch("roles"), "credential_ids" => ids, "providers" => value.fetch("providers"),
        "most_at_once" => most }
    end

    # forbidden when an agent with these fields would be outside the
    # manager's limits or its own standing (FR-208): a role other than
    # Builder or General or one its limits do not name, a credential
    # outside them, connecting on its own naming a provider outside them, a
    # permission the manager lacks, Manage agents at all, Read the board at
    # all, or a strength rank above the manager's. fields holds only what
    # the call sets; for Connect, the defaults the owner's Connect would
    # give. own: the agent connects on its own.
    def limit_refusals(manager, fields, own:)
      grant = limits(manager) || {}
      forbidden = false
      if fields.key?(:role)
        forbidden ||= !ROLES.include?(fields[:role]) || !grant.fetch("roles", []).include?(fields[:role])
      end
      if fields.key?(:credential_id) && fields[:credential_id]
        forbidden ||= !grant.fetch("credential_ids", []).include?(fields[:credential_id])
      end
      forbidden ||= !grant.fetch("providers", []).include?(fields[:provider]) if own && fields.key?(:provider)
      if fields.key?(:permissions)
        forbidden ||= fields[:permissions].any? { |column, on| on && !manager.public_send(column) }
      end
      forbidden ||= !fields[:manage_agents].nil? if fields.key?(:manage_agents)
      forbidden ||= fields[:board_read] == true
      forbidden ||= fields[:may_add_actions] == true
      forbidden ||= fields[:strength_rank].to_i > manager.strength_rank if fields.key?(:strength_rank)
      forbidden ? [ "forbidden" ] : []
    end

    # agent_limit for a manager's Connect (FR-208): its agents not removed
    # at its most at once; that many connected in the last 60 minutes,
    # removed ones included; the roster's seats not removed at the plan's
    # agents count the app last sent; or no count sent yet.
    def connect_refusals(ctx, manager)
      most = limits(manager).fetch("most_at_once")
      added = Seat.where(workspace_id: ctx.workspace.id, added_by_seat_id: manager.id)
      workspace = ctx.workspace
      limited = added.where(removed_at: nil).count >= most ||
        added.where("created_at > ?", ctx.at - WINDOW).count >= most ||
        workspace.plan_agents_count_sent_at.nil? ||
        (!workspace.plan_agents_count.nil? &&
          Seat.where(workspace_id: workspace.id, removed_at: nil).count >= workspace.plan_agents_count)
      limited ? [ "agent_limit" ] : []
    end

    # forbidden for a seat's resume of its agent that it did not pause
    # itself (the owner's, or anything else's, pause stays until the
    # owner resumes it), and for a seat's change that turns a disabled
    # agent on: only the owner enables a seat again (ADR 0042 item 4, the
    # owner keeps every power; ruled under question 65).
    def resume_refusals(manager, agent)
      paused = Event.where(workspace_id: agent.workspace_id, type: "seat.paused", subject_id: agent.id).order(:seq).last
      paused&.actor_kind == "seat" && paused.actor_id == manager.id ? [] : [ "forbidden" ]
    end

    def enable_refusals(agent, values) = values[:enabled] == true && !agent.enabled ? [ "forbidden" ] : []

    # --- what reads show while the switch is on --------------------------------

    # The seat's new fields for the roster and the floor, or none while the
    # switch is off.
    def seat_fields(seat)
      return {} unless enabled?

      adder = seat.added_by_seat_id && Seat.find_by(id: seat.added_by_seat_id, workspace_id: seat.workspace_id)
      { manage_agents: limits(seat), added_by_seat_id: seat.added_by_seat_id, added_by_name: adder&.name }
    end

    # --- the token in stored text (FR-209) -------------------------------------

    # Raises Invalid when the switch is on and a command that stores text
    # carries a Leverage token anywhere in its body.
    def check_text!(request)
      return unless enabled? && TEXT_COMMANDS.include?(request.command)
      return unless token_in?(request.params)

      raise Transitions::Invalid, "Text may not hold an agent's token."
    end

    def token_in?(value)
      case value
      when String then TOKEN.match?(value)
      when Hash then value.each_value.any? { |item| token_in?(item) }
      when Array then value.any? { |item| token_in?(item) }
      else false
      end
    end

    # --- lineage and the judging rules (FR-208) --------------------------------

    # The seat's lineage: every seat linked to it by "added by", in either
    # direction and through any number of links, removed seats included,
    # and the seat itself. A seat has one adder, so the lineage is the tree
    # under the topmost seat above it.
    def lineage_ids(seat)
      sql = <<~SQL.squish
        WITH RECURSIVE up(id, added_by_seat_id) AS (
          SELECT id, added_by_seat_id FROM seats WHERE id = :id AND workspace_id = :workspace_id
          UNION SELECT seats.id, seats.added_by_seat_id FROM seats JOIN up ON seats.id = up.added_by_seat_id WHERE seats.workspace_id = :workspace_id
        ), root AS (SELECT id FROM up WHERE added_by_seat_id IS NULL),
        down(id) AS (
          SELECT id FROM root
          UNION SELECT seats.id FROM seats JOIN down ON seats.added_by_seat_id = down.id WHERE seats.workspace_id = :workspace_id
        )
        SELECT id FROM down
      SQL
      ids = ApplicationRecord.lease_connection.select_values(
        ApplicationRecord.sanitize_sql([ sql, { id: seat.id, workspace_id: seat.workspace_id } ]))
      ids.empty? ? [ seat.id ] : ids
    end

    # Whether any seat of the workspace was added by a seat.
    def linked_workspace?(workspace_id) = links? && Seat.where(workspace_id: workspace_id).where.not(added_by_seat_id: nil).exists?

    # Whether the lineage rule reads anything for the seat: while the
    # switch is on (ADR 0042 item 7, amended 2026-12-08), and while it is
    # off for a seat linked to another, a grant stored while it was on.
    # With neither, the existing rules already keep a seat from what it
    # built, and nothing changes.
    def lineage_for(seat)
      linked = links? && (added?(seat) ||
        Seat.where(workspace_id: seat.workspace_id, added_by_seat_id: seat.id).exists?)
      return unless enabled? || linked

      linked ? lineage_ids(seat) : [ seat.id ]
    end

    # The ids of the tasks whose work the seat may not judge (a relation of
    # task ids), or nil when the lineage rule reads nothing for it: tasks
    # whose builder or past holders are in its lineage. Creator/drafter
    # lineage is enforced separately on task.before_ready checks
    # (ADR 0042 item 7, amended 2026-12-08).
    def unjudgeable_task_ids(seat)
      lineage = lineage_for(seat)
      return unless lineage

      workspace = seat.workspace_id
      grants = Event.where(workspace_id: workspace, type: Leases::BUILDER_GRANT)
        .where("payload ->> 'seat_id' IN (?)", lineage).where.not(task_id: nil).select(:task_id)
      leases = Event.where(workspace_id: workspace, type: Rules::ProviderRecord::LEASE_GRANTS)
        .where("payload ->> 'lease_seat_id' IN (?)", lineage).where.not(task_id: nil).select(:task_id)
      tasks = Task.where(workspace_id: workspace)
      tasks.where(builder_seat_id: lineage).or(tasks.where(holder_seat_id: lineage)).or(tasks.where(id: grants))
        .or(tasks.where(id: leases)).select(:id)
    end

    # Whether the seat may judge the task's work: it was not added by a
    # seat, and no seat of its lineage built or held the task. Scoped to
    # task_id via unjudgeable_seat_ids so it uses the (workspace_id,
    # task_id, seq) index on events rather than scanning workspace-wide.
    def may_judge_task?(seat, task_id)
      return false if added?(seat)
      return true unless task_id

      !unjudgeable_seat_ids(seat.workspace_id, task_id).include?(seat.id)
    end

    # The seat ids that may not judge task_id under the builder/holder
    # lineage rule (a Set), read once per review so Eligibility::ReviewFacts#may_judge?
    # stays O(1) queries regardless of how many reviewers exist (issue #369).
    # Returns the exact dual of unjudgeable_task_ids: every seat whose
    # lineage_for intersects the seats that built or held task_id.
    def unjudgeable_seat_ids(workspace_id, task_id, linked: nil)
      return Set.new unless task_id

      linked = linked_workspace?(workspace_id) if linked.nil?
      return Set.new unless enabled? || linked

      touching = task_lineage_seats(workspace_id, task_id)
      return Set.new if touching.empty?
      return touching unless linked

      expanded = expand_lineages(workspace_id, touching.to_a, linked_only: !enabled?)
      enabled? ? touching | expanded : expanded
    end

    def task_lineage_seats(workspace_id, task_id)
      sql = <<~SQL.squish
        SELECT builder_seat_id::text FROM tasks WHERE id = :task_id AND workspace_id = :workspace_id AND builder_seat_id IS NOT NULL
        UNION SELECT holder_seat_id::text FROM tasks WHERE id = :task_id AND workspace_id = :workspace_id AND holder_seat_id IS NOT NULL
        UNION SELECT payload ->> 'seat_id' FROM events WHERE workspace_id = :workspace_id AND task_id = :task_id AND type = :builder_grant AND payload ->> 'seat_id' IS NOT NULL
        UNION SELECT payload ->> 'lease_seat_id' FROM events WHERE workspace_id = :workspace_id AND task_id = :task_id AND type IN (:lease_grants) AND payload ->> 'lease_seat_id' IS NOT NULL
      SQL
      ApplicationRecord.lease_connection.select_values(
        ApplicationRecord.sanitize_sql([ sql, {
          task_id: task_id, workspace_id: workspace_id,
          builder_grant: Leases::BUILDER_GRANT, lease_grants: Rules::ProviderRecord::LEASE_GRANTS
        } ])).to_set
    end

    # Whether a task.before_ready rule_check job is excluded for seat because
    # seat or a seat in its lineage created the task (task.created actor) or
    # finished its contract_draft job (ADR 0042 item 7, amended 2026-12-08;
    # widens own_draft_check? to lineage and enforces at both claim and
    # submit_job_result).
    def before_ready_lineage_excluded?(seat, job)
      return false unless job.kind == "rule_check" && job.task_id && job.target_id
      return false unless RuleCheck.exists?(workspace_id: job.workspace_id, id: job.target_id, hook: "task.before_ready")

      touching = task_creator_drafter_seats(job.workspace_id, job.task_id)
      return false if touching.empty?
      return true if touching.include?(seat.id)
      return false unless linked_workspace?(job.workspace_id)

      expand_lineages(job.workspace_id, touching.to_a).include?(seat.id)
    end

    def task_creator_drafter_seats(workspace_id, task_id)
      sql = <<~SQL.squish
        SELECT actor_id::text FROM events WHERE workspace_id = :workspace_id AND task_id = :task_id AND type = 'task.created' AND actor_kind = 'seat' AND actor_id IS NOT NULL
        UNION SELECT claimed_by_seat_id::text FROM jobs WHERE workspace_id = :workspace_id AND task_id = :task_id AND kind = 'contract_draft' AND state = 'finished' AND claimed_by_seat_id IS NOT NULL
      SQL
      ApplicationRecord.lease_connection.select_values(
        ApplicationRecord.sanitize_sql([ sql, { task_id: task_id, workspace_id: workspace_id } ])).to_set
    end

    def expand_lineages(workspace_id, seat_ids, linked_only: false)
      return Set.new if seat_ids.empty? || !links?

      filter = if linked_only
        "WHERE EXISTS (SELECT 1 FROM seats s WHERE s.workspace_id = :workspace_id " \
          "AND ((s.id = down.id AND s.added_by_seat_id IS NOT NULL) OR s.added_by_seat_id = down.id))"
      else
        ""
      end
      sql = <<~SQL.squish
        WITH RECURSIVE up(id, added_by_seat_id) AS (
          SELECT id, added_by_seat_id FROM seats WHERE id IN (:ids) AND workspace_id = :workspace_id
          UNION SELECT seats.id, seats.added_by_seat_id FROM seats JOIN up ON seats.id = up.added_by_seat_id WHERE seats.workspace_id = :workspace_id
        ), roots AS (SELECT id FROM up WHERE added_by_seat_id IS NULL),
        down(id) AS (
          SELECT id FROM roots
          UNION SELECT seats.id FROM seats JOIN down ON seats.added_by_seat_id = down.id WHERE seats.workspace_id = :workspace_id
        )
        SELECT down.id FROM down #{filter}
      SQL
      ApplicationRecord.lease_connection.select_values(
        ApplicationRecord.sanitize_sql([ sql, { ids: seat_ids, workspace_id: workspace_id } ])).to_set
    end

    # Whether the seat may hold or finish the job: an added agent takes no
    # job at all; the builder/holder lineage rule keeps a seat from a judging
    # job about a task its lineage built or held; and the creator/drafter
    # lineage rule keeps a seat from a task.before_ready rule_check about a
    # task its lineage created or drafted.
    def may_take_job?(seat, job)
      return false if added?(seat)
      return true unless JUDGING_JOBS.include?(job.kind)
      return false unless may_judge_task?(seat, job.task_id)

      !before_ready_lineage_excluded?(seat, job)
    end

    # A review refused not_eligible at its verdict goes back to the queue
    # (FR-208): the reviewer's lease ends and review.released is written,
    # as release_review writes it, then ReviewerEligibility re-evaluates
    # the waiting review. A job refused at its result is left to its run
    # timeout, which queues it again; meanwhile the seat is not given it
    # (Jobs.next_for).
    def after_refusal(ctx, entry, refusal)
      return unless refusal.code == "not_eligible" && %w[pass_review fail_review].include?(entry.command)

      return_review(ctx, entry.review)
    end

    def return_review(ctx, review)
      task = Task.find_by!(id: review.task_id, workspace_id: review.workspace_id)
      pending = PendingTransitions.of(task)
      PendingTransitions.cancel(ctx, pending, "invalid_state") if pending
      Leases.end_lease(ctx, review)
      review.update!(reviewer_seat_id: nil, credential_id: nil)
      ctx.emit("review.released", task: task, subject: review, payload: {})
      ReviewerEligibility.after_events(ctx)
    end

    # The providers of every ancestor seat that added (directly or through
    # a chain) any of these seats, by seat id: an ancestor holding an added
    # builder's token can build as it on its own provider (FR-208, ADR 0042
    # item 8).
    def adder_providers(seat_ids)
      return {} if seat_ids.empty? || !links?

      sql = <<~SQL.squish
        WITH RECURSIVE ancestors(origin_id, workspace_id, ancestor_id) AS (
          SELECT id, workspace_id, added_by_seat_id FROM seats WHERE id IN (:ids) AND added_by_seat_id IS NOT NULL
          UNION
          SELECT ancestors.origin_id, ancestors.workspace_id, seats.added_by_seat_id
          FROM seats JOIN ancestors ON seats.id = ancestors.ancestor_id
          WHERE seats.workspace_id = ancestors.workspace_id AND seats.added_by_seat_id IS NOT NULL
        )
        SELECT DISTINCT ancestors.origin_id, seats.provider
        FROM ancestors
        JOIN seats ON seats.id = ancestors.ancestor_id AND seats.workspace_id = ancestors.workspace_id
        WHERE seats.provider IS NOT NULL
      SQL
      rows = ApplicationRecord.lease_connection.select_rows(
        ApplicationRecord.sanitize_sql([ sql, { ids: seat_ids } ])
      )
      rows.each_with_object({}) do |(origin_id, provider), map|
        (map[origin_id] ||= []) << provider
      end
    end
  end
end
