module Leverage
  module LogAudit
    # The event history binds a reply to its current attempt and a cost
    # report to that attempt's original seat and project. None of these
    # decisions use the mutable state of a mention or the seat's current work.
    # For stored attempts, the recorded ceiling must also match the report.
    class Directing
      CREDENTIAL_REPORTS = %w[credential.limit_reached credential.signed_out].freeze
      ATTEMPT_LENGTH = 10.minutes
      REPLY_COMMANDS = %w[reply_to_mention reply_to_agent_mention].freeze

      def initialize(workspace_id)
        @workspace_id = workspace_id
        @projects = {}
        @mentions = {}
        @attempts = {}
        @capabilities = {}
        @responses = {}
      end

      # Read the history even when the caller is only auditing its tail.
      def findings(group, after_seq)
        group.events.flat_map do |event|
          problems = inspect_event(event, group.events)
          event.seq <= after_seq ? [] : problems.map { |message| "seq #{event.seq}: #{message}" }
        end
      end

      # Tag targets and their owning tasks are immutable. The latest row
      # can have a newer revision or be removed by the time this is read.
      def self.automatic_resolution?(resolved, events, states)
        return false unless automatic_resolution_event?(resolved)
        kind, state = resolved.payload.values_at("kind", "state")
        return false unless %w[blocked wait].include?(kind) && state == "resolved" &&
          resolved.subject_kind == "task_tag" && resolved.task_id && !%w[done cancelled].include?(states[resolved.task_id])

        done = events.find do |event|
          event.type == "task.done" && event.id == resolved.cause_id && event.workspace_id == resolved.workspace_id &&
            event.command_id == resolved.command_id && event.at == resolved.at && event.seq < resolved.seq
        end
        return false unless done&.task_id && done.task_id != resolved.task_id

        TaskTag.exists?(workspace_id: resolved.workspace_id, id: resolved.subject_id, task_id: resolved.task_id, target_task_id: done.task_id)
      end

      def self.automatic_resolution_event?(event)
        event.type == "task.tag_resolved" && event.payload["resolution_source"] == "named_task_done"
      end

      # The pairing is exact: a comment with the same id, task, round,
      # actor and command must be the posted reply, and it precedes the
      # mention's close. A mention of an owner has no paid attempt.
      def self.comment_pair?(comment, reply)
        reply.type == "mention.replied" && reply.payload["reply_comment_id"] == comment.subject_id &&
          reply.payload["reply_chat_message_id"].nil? && same_post?(comment, reply) &&
          comment.task_id && reply.task_id == comment.task_id && reply.round == comment.round
      end

      def self.chat_pair?(message, reply)
        message.type == "chat.message_posted" && message.subject_kind == "chat_message" &&
          message.subject_id == reply.payload["reply_chat_message_id"] && reply.payload["reply_comment_id"].nil? &&
          message.payload["reply_to_mention_id"] == reply.subject_id && same_post?(message, reply)
      end

      def self.same_post?(post, reply)
        post.at == reply.at && post.command_id && post.command_id == reply.command_id && post.seq < reply.seq &&
          post.actor_kind == reply.actor_kind && post.actor_id == reply.actor_id
      end

      private

      def inspect_event(event, siblings)
        case event.type
        when "task.created" then remember_project(event.task_id, event.project_id)
        when "task.changed" then remember_project(event.task_id, event.payload["project_id"])
        when "seat.capabilities_declared" then capability_declaration(event)
        when "chat.message_posted" then chat_post(event, siblings)
        when "mention.created" then create(event, siblings)
        when "mention.started" then start(event)
        when "mention.attempt_ended" then end_attempt(event, siblings)
        when "mention.rearmed" then rearm(event)
        when "mention.replied" then reply(event, siblings)
        when "mention.withdrawn" then withdraw(event)
        when "cost.reported"
          event.subject_kind == "mention_attempt" ? cost(event) : []
        when *CREDENTIAL_REPORTS
          event.payload["mention_attempt_id"] ? interruption(event, siblings) : []
        when "access.response_saved" then save_response(event)
        when "access.response_read" then read_response(event)
        else []
        end
      end

      def remember_project(task_id, project_id)
        @projects[task_id] = project_id
        []
      end

      def capability_declaration(event)
        capabilities = event.payload["capabilities"]
        unless capabilities.is_a?(Array) && event.actor_kind == "seat" && event.actor_id == event.subject_id && event.subject_kind == "seat" &&
            event.command_id && event.task_id.nil? && Seat.exists?(workspace_id: @workspace_id, id: event.actor_id)
          return [ "capability declaration does not belong to the acting seat" ]
        end

        @capabilities[event.subject_id] = capabilities
        []
      end

      def chat_post(event, siblings)
        parent = event.payload["reply_to_mention_id"]
        return [] if parent.nil? && owner_actor?(event)

        if parent && siblings.any? { |other| other.type == "mention.replied" && other.subject_id == parent && self.class.chat_pair?(event, other) }
          []
        else
          [ "chat reply has no matching mention reply" ]
        end
      end

      def create(event, siblings)
        id = event.subject_id
        payload = event.payload
        seat = payload["seat_id"]
        project = payload["billing_project_id"]
        source = source_of(event, siblings)
        problems = []
        problems << "mention creation reuses a mention id" if @mentions.key?(id)
        unless source && (event.actor_kind == "seat" || (owner_actor?(event) && seat))
          problems << "mention creation must follow its chat message or comment from the same actor"
        end
        if source
          parent = parent_of(source, siblings)
          problems << "mention creation changes its owner message" unless owner_message(source, parent) == owner_message_of(payload)
          unless captured_project(source, parent) == project
            problems << "mention creation has the wrong captured project"
          end
        end
        @mentions[id] = { seat: seat, project: project, owner_message: owner_message_of(payload),
          source_kind: source&.subject_kind, task: source&.task_id, state: "waiting", rearm_required: false }
        problems
      end

      def source_of(event, siblings)
        chat, comment = event.payload.values_at("source_chat_message_id", "source_comment_id")
        expected = chat ? [ "chat.message_posted", "chat_message", chat ] : [ "comment.added", "comment", comment ]
        siblings.find do |source|
          expected == [ source.type, source.subject_kind, source.subject_id ] && self.class.same_post?(source, event)
        end
      end

      def parent_of(source, siblings)
        if source.type == "chat.message_posted"
          @mentions[source.payload["reply_to_mention_id"]]
        else
          reply = siblings.find { |event| self.class.comment_pair?(source, event) }
          @mentions[reply.subject_id] if reply
        end
      end

      def owner_message(source, parent)
        return parent[:owner_message] if parent
        return unless source.actor_kind == "owner"

        [ source.subject_kind, source.subject_id ]
      end

      def owner_message_of(payload)
        if payload["owner_chat_message_id"]
          [ "chat_message", payload["owner_chat_message_id"] ]
        else
          [ "comment", payload["owner_comment_id"] ]
        end
      end

      def captured_project(source, parent)
        return parent[:project] if parent

        task_id = source.type == "chat.message_posted" ? source.payload["task_id"] : source.task_id
        @projects[task_id]
      end

      def start(event)
        mention = @mentions[event.subject_id]
        id = event.payload["attempt_id"]
        return [ "mention start requires Ask again for this waiting mention" ] if mention&.fetch(:rearm_required)

        problems = []
        unless mention && mention[:state] == "waiting" && id && !@attempts.key?(id)
          return [ "mention start requires a waiting mention and a new attempt id" ]
        end
        unless seat_actor?(event, mention)
          problems << "mention start was not by the mentioned seat"
        end
        unless @capabilities.fetch(mention[:seat], []).include?("mention")
          problems << "mention start was by a seat that has not declared mention"
        end
        mention[:state] = "started"
        mention[:attempt] = id
        @attempts[id] = { mention: event.subject_id, credential_id: event.payload["credential_id"],
          due_at: event.at + ATTEMPT_LENGTH, ending: nil, reported: false }
        problems
      end

      def end_attempt(event, siblings)
        mention, attempt = current_attempt(event)
        return [ "mention attempt ending does not name its current open attempt" ] unless mention && mention[:state] == "started" && attempt && !attempt[:ending]

        ending = event.payload["ending"]
        problems = if ending == "timed_out"
          if event.actor_kind == "app" && event.actor_id.nil? && event.command_id.nil? &&
              event.effective_at == attempt[:due_at] && event.at >= attempt[:due_at]
            []
          else
            [ "mention timeout did not run as a workspace timer at the attempt deadline" ]
          end
        elsif ending == "interrupted" && interruption_linked?(event, siblings)
          []
        elsif ending == "failed"
          reported_failure?(event, mention, attempt) ? [] : [ "mention failure was not reported by the mentioned seat for its open attempt" ]
        else
          [ "mention attempt interruption has no paired withdrawal or helper report" ]
        end
        attempt[:ending] = ending
        mention.merge!(state: "waiting", rearm_required: true)
        problems
      end

      # FR-128: only the mentioned seat ends its own open attempt as failed,
      # at the time of its command, with nothing about a task.
      def reported_failure?(event, mention, attempt)
        seat_actor?(event, mention) && event.effective_at == event.at && event.at < attempt[:due_at] && attempt_only?(event)
      end

      def interruption_linked?(ended, siblings)
        siblings.any? do |event|
          next false unless event.actor_kind == ended.actor_kind && event.actor_id == ended.actor_id && event.command_id == ended.command_id

          (event.type == "mention.withdrawn" && event.subject_id == ended.subject_id && event.seq > ended.seq) ||
            (CREDENTIAL_REPORTS.include?(event.type) && event.payload["mention_attempt_id"] == ended.payload["attempt_id"])
        end
      end

      def rearm(event)
        mention, attempt = current_attempt(event)
        if owner_actor?(event) && mention && mention[:rearm_required] && attempt && %w[timed_out interrupted failed].include?(attempt[:ending])
          mention[:rearm_required] = false
          []
        else
          [ "mention rearm must be by the owner and name the latest ended attempt" ]
        end
      end

      def withdraw(event)
        mention = @mentions[event.subject_id]
        return [ "mention withdrawal does not name a waiting or started mention" ] unless mention && %w[waiting started].include?(mention[:state])

        attempt = @attempts[mention[:attempt]]
        return [ "mention withdrawal must end its live attempt first" ] if attempt && !attempt[:ending]
        return [ "mention withdrawal must be by the owner or app" ] unless owner_actor?(event) || event.actor_kind == "app"

        mention.merge!(state: "withdrawn", rearm_required: false)
        []
      end

      def reply(event, siblings)
        mention = @mentions[event.subject_id]
        return [ "mention reply has no preceding mention" ] unless mention

        problems = reply_attempt(event, mention)
        posts = siblings.select do |other|
          self.class.chat_pair?(other, event) || (other.type == "comment.added" && self.class.comment_pair?(other, event))
        end
        post = posts.first
        unless posts.one? && post.subject_kind == mention[:source_kind] &&
            (post.type != "comment.added" || event.task_id == mention[:task])
          problems << "mention reply has no matching chat message or task comment"
        end
        if siblings.any? { |other| lease_change?(other) }
          problems << "mention reply cannot renew, release, or grant a lease"
        end
        mention.merge!(state: "replied", rearm_required: false) if problems.empty?
        problems
      end

      def reply_attempt(event, mention)
        if mention[:seat].nil?
          return [] if owner_actor?(event) && event.payload["attempt_id"].nil? && mention[:state] == "waiting"

          return [ "mention reply to the owner must be for a waiting mention without an attempt" ]
        end
        return [ "mention reply was not by the mentioned seat" ] unless seat_actor?(event, mention)

        _, attempt = current_attempt(event)
        unless mention[:state] == "started" && attempt && attempt[:ending].nil? && event.at < attempt[:due_at]
          return [ "mention reply does not name the current open attempt" ]
        end

        attempt[:ending] = "replied"
        []
      end

      def current_attempt(event)
        mention = @mentions[event.subject_id]
        id = event.payload["attempt_id"]
        [ mention, @attempts[id] ] if mention && id && mention[:attempt] == id
      end

      def cost(event)
        attempt = @attempts[event.subject_id]
        return [ "mention cost has no preceding attempt" ] unless attempt

        mention = @mentions.fetch(attempt[:mention])
        problems = []
        problems << "mention cost was not by the mentioned seat" unless seat_actor?(event, mention)
        problems << "mention cost did not use the captured project" unless event.project_id == mention[:project]
        problems << "mention cost must not name a task or lease" unless attempt_only?(event)
        problems << "mention cost for this attempt was already reported" if attempt[:reported]
        recorded = stored_ceilings[event.subject_id]
        if !attempt[:reported] && !recorded.nil? && recorded != (event.payload["run_ceiling_reached"] == true)
          problems << "mention run ceiling does not match the stored attempt"
        end
        attempt[:reported] = true
        problems
      end

      def stored_ceilings
        @stored_ceilings ||= MentionAttempt.where(workspace_id: @workspace_id).pluck(:id, :run_ceiling_reached).to_h
      end

      def interruption(event, siblings)
        id = event.payload["mention_attempt_id"]
        attempt = @attempts[id]
        return [ "mention interruption has no preceding attempt" ] unless attempt

        mention = @mentions.fetch(attempt[:mention])
        problems = []
        unless event.actor_kind == "app" && event.command_id && event.subject_kind == "credential" &&
            Helper.exists?(workspace_id: @workspace_id, id: event.actor_id)
          problems << "mention interruption was not from a helper"
        end
        problems << "mention interruption did not name the mentioned seat" unless event.payload["seat_id"] == mention[:seat]
        unless attempt[:credential_id] && event.subject_id == attempt[:credential_id]
          problems << "mention interruption did not use the captured credential"
        end
        problems << "mention interruption did not use the captured project" unless event.project_id == mention[:project]
        unless attempt_only?(event) && siblings.none? { |other| lease_change?(other) || other.task_id }
          problems << "mention interruption must not name a task, review, job or lease"
        end
        if attempt[:ending].nil? && siblings.none? { |other| ends_same_attempt?(other, attempt[:mention], id) }
          problems << "mention interruption did not end the current attempt"
        end
        problems
      end

      def ends_same_attempt?(event, mention, id)
        event.type == "mention.attempt_ended" && event.subject_id == mention &&
          event.payload.values_at("attempt_id", "ending") == [ id, "interrupted" ]
      end

      def attempt_only?(event)
        event.task_id.nil? && event.round.nil? &&
          event.payload.values_at("task_id", "job_id", "review_id", "lease_id", "lease_event_id", "lease_seat_id").all?(&:nil?)
      end

      def lease_change?(event)
        %w[task.claimed task.released task.lease_expired task.briefing_acknowledged review.started review.released
           review.lease_expired action.lease_granted credential.switched hold.opened hold.closed].include?(event.type) ||
          event.payload["lease_seat_id"] ||
          (event.type == "check.finished" && %w[comment.added lease.length].include?(event.payload["hook"]))
      end

      def seat_actor?(event, mention)
        event.actor_kind == "seat" && event.command_id && mention[:seat] && event.actor_id == mention[:seat]
      end

      def owner_actor?(event) = event.actor_kind == "owner" && event.actor_id && event.command_id

      def save_response(event)
        response = event.payload["response_id"]
        problems = response_identity(event, "saved")
        problems << "access response saved was not by the owner" unless owner_actor?(event)
        problems << "access response saved more than once" if @responses.key?(response)
        @responses[response] ||= { request: event.subject_id, seat: event.payload["asking_seat_id"], read: false }
        problems
      end

      def read_response(event)
        response = event.payload["response_id"]
        saved = @responses[response]
        problems = response_identity(event, "read")
        unless saved && saved.values_at(:request, :seat) == [ event.subject_id, event.payload["asking_seat_id"] ]
          problems << "access response read does not match the saved response and asking seat"
        end
        problems << "access response read was already read" if saved && saved[:read]
        unless event.actor_kind == "app" && event.actor_id.nil? && event.command_id == AccessRequest.response_read_key(response)
          problems << "access response read must use the response id as its key under the app actor"
        end
        saved[:read] = true if saved
        problems
      end

      def response_identity(event, action)
        request = AccessRequest.find_by(workspace_id: @workspace_id, id: event.subject_id, task_id: event.task_id,
          asking_seat_id: event.payload["asking_seat_id"]) if event.subject_kind == "access_request"
        if request && AccessResponse.exists?(workspace_id: @workspace_id, id: event.payload["response_id"], access_request_id: request.id)
          []
        else
          [ "access response #{action} does not name its request, task and asking seat" ]
        end
      end
    end
  end
end
