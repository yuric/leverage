require "json_schemer"

module Leverage
  # Agents that manage agents (PRD FR-207 to FR-209, proposed; ADR 0042,
  # Proposed). A seat the owner gives Manage agents, with its limits, may
  # connect, change, pause, resume and remove the agents it added, through
  # the owner's own commands run with the seat as actor: this module holds
  # the switch, the limits, the added refusals of those commands, and the
  # two judging rules every claim and every verdict or result reads.
  #
  # Everything here sits behind the server switch
  # LEVERAGE_AGENT_MANAGEMENT_ENABLED, on only when it is "true". The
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

    # The role a seat may give an agent: an agent a seat adds is a builder
    # (ADR 0042 as ruled: no judging role, and General is not given either).
    ROLES = %w[builder].freeze
    MOST_AT_ONCE = (1..10)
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

    def enabled? = ENV.fetch(SWITCH, nil) == "true"

    # What Http::RequestSchema answered for a body with this field before
    # the field existed, made by the same validator: while the switch is off
    # the owner's Manage agents field and the plan count get exactly that.
    def unknown_field(name)
      error = JSONSchemer.schema({ "type" => "object", "additionalProperties" => false }).validate({ name => nil }).first
      "The body does not match the contract: #{error.fetch("data_pointer")} #{error.fetch("error")}"
    end

    # --- the grant -------------------------------------------------------------

    # Whether a seat added this one: such an agent only builds.
    # A walk on an earlier schema (the backup tests' beta.8) has no column.
    def added?(seat) = seat&.has_attribute?(:added_by_seat_id) && seat.added_by_seat_id.present?

    # Whether the seats table has the column: false on an earlier schema.
    def links? = Seat.column_names.include?("added_by_seat_id")

    # The seats of a relation that no seat added.
    def not_added(seats) = links? ? seats.where(added_by_seat_id: nil) : seats

    # The seat's limits while the switch is on and it has Manage agents.
    def limits(seat) = (seat.manage_agents if enabled? && seat&.manage_agents.present?)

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
      usable = enabled? && seat.enabled && !seat.paused && seat.removed_at.nil? && seat.manage_agents.present?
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

    # The owner's Manage agents value from a Connect or Change body: nil
    # for off, else the limits, stored with their keys in a fixed order.
    # 422 invalid while the switch is off, or for a credential outside
    # Credentials. The body's schema has checked the shape. While the
    # switch is off the field is refused even as null, with the message the
    # body's schema gave an unknown field before Manage agents existed.
    def owner_value(ctx, value)
      raise Transitions::Invalid, unknown_field("manage_agents") unless enabled?
      return nil if value.nil?

      ids = value.fetch("credential_ids")
      known = Credential.where(workspace_id: ctx.workspace.id, id: ids).count
      raise Transitions::Invalid, "Manage agents names a credential that is not in Credentials." unless known == ids.size

      most = value.fetch("most_at_once")
      raise Transitions::Invalid, "Manage agents allows from 1 to 10 agents at once." unless MOST_AT_ONCE.cover?(most)
      raise Transitions::Invalid, "Manage agents gives Builder only." unless (value.fetch("roles") - ROLES).empty?

      { "roles" => value.fetch("roles"), "credential_ids" => ids, "providers" => value.fetch("providers"),
        "most_at_once" => most }
    end

    # forbidden when an agent with these fields would be outside the
    # manager's limits or its own standing (FR-208): a role other than
    # Builder or one its limits do not name, a credential outside
    # them, connecting on its own naming a provider outside them, a
    # permission the manager lacks, Manage agents at all, or a strength rank
    # above the manager's. fields holds only what the call sets; for
    # Connect, the defaults the owner's Connect would give. own: the agent
    # connects on its own.
    def limit_refusals(manager, fields, own:)
      grant = manager.manage_agents || {}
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
      forbidden ||= fields[:strength_rank].to_i > manager.strength_rank if fields.key?(:strength_rank)
      forbidden ? [ "forbidden" ] : []
    end

    # agent_limit for a manager's Connect (FR-208): its agents not removed
    # at its most at once; that many connected in the last 60 minutes,
    # removed ones included; the roster's seats not removed at the plan's
    # agents count the app last sent; or no count sent yet.
    def connect_refusals(ctx, manager)
      most = manager.manage_agents.fetch("most_at_once")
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
      { manage_agents: seat.manage_agents, added_by_seat_id: seat.added_by_seat_id, added_by_name: adder&.name }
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
          UNION SELECT seats.id, seats.added_by_seat_id FROM seats JOIN up ON seats.id = up.added_by_seat_id
        ), root AS (SELECT id FROM up WHERE added_by_seat_id IS NULL),
        down(id) AS (
          SELECT id FROM root
          UNION SELECT seats.id FROM seats JOIN down ON seats.added_by_seat_id = down.id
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
    # switch is on, and while it is off for a seat linked to another, a
    # grant stored while it was on. With neither, the existing rules
    # already keep a seat from what it built, and nothing changes.
    def lineage_for(seat)
      linked = links? && (added?(seat) ||
        Seat.where(workspace_id: seat.workspace_id, added_by_seat_id: seat.id).exists?)
      return unless enabled? || linked

      linked ? lineage_ids(seat) : [ seat.id ]
    end

    # The ids of the tasks whose work the seat may not judge (a relation of
    # task ids), or nil when the lineage rule reads nothing for it: tasks
    # whose builder, past holders, adding seat (the task.created actor) or
    # contract drafter (the seat that finished its contract_draft job) are
    # in its lineage.
    def unjudgeable_task_ids(seat)
      lineage = lineage_for(seat)
      return unless lineage

      workspace = seat.workspace_id
      grants = Event.where(workspace_id: workspace, type: Leases::BUILDER_GRANT)
        .where("payload ->> 'seat_id' IN (?)", lineage).where.not(task_id: nil).select(:task_id)
      leases = Event.where(workspace_id: workspace, type: Rules::ProviderRecord::LEASE_GRANTS)
        .where("payload ->> 'lease_seat_id' IN (?)", lineage).where.not(task_id: nil).select(:task_id)
      created = Event.where(workspace_id: workspace, type: "task.created", actor_kind: "seat", actor_id: lineage)
        .select(:task_id)
      drafted = Job.where(workspace_id: workspace, kind: "contract_draft", state: "finished", claimed_by_seat_id: lineage)
        .where.not(task_id: nil).select(:task_id)
      tasks = Task.where(workspace_id: workspace)
      tasks.where(builder_seat_id: lineage).or(tasks.where(holder_seat_id: lineage)).or(tasks.where(id: grants))
        .or(tasks.where(id: leases)).or(tasks.where(id: created)).or(tasks.where(id: drafted)).select(:id)
    end

    # Whether the seat may judge the task's work: it was not added by a
    # seat, and no seat of its lineage built, held, added or drafted it.
    def may_judge_task?(seat, task_id)
      return false if added?(seat)
      return true unless task_id

      excluded = unjudgeable_task_ids(seat)
      excluded.nil? || !excluded.exists?(id: task_id)
    end

    # Whether the seat may hold or finish the job: an added agent takes no
    # job at all; the lineage rule keeps a seat from a judging job about a
    # task of its lineage.
    def may_take_job?(seat, job)
      return false if added?(seat)
      return true unless JUDGING_JOBS.include?(job.kind)

      may_judge_task?(seat, job.task_id)
    end

    # A review refused not_eligible at its verdict goes back to the queue
    # (FR-208): the reviewer's lease ends and review.released is written,
    # as release_review writes it. A job refused at its result is left to
    # its run timeout, which queues it again; meanwhile the seat is not
    # given it (Jobs.next_for).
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
    end

    # The providers of the seats that added any of these seats, by seat
    # id: a seat that added a builder holds its token and can build as it
    # on its own provider (FR-208, ADR 0042 item 8).
    def adder_providers(seat_ids)
      return {} if seat_ids.empty? || !links?

      added = Seat.where(id: seat_ids).where.not(added_by_seat_id: nil).pluck(:id, :added_by_seat_id).to_h
      return {} if added.empty?

      providers = Seat.where(id: added.values.uniq).pluck(:id, :provider).to_h
      added.transform_values { |adder| providers[adder] }.compact
    end
  end
end
