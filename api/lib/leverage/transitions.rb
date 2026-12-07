module Leverage
  # The transition function: the only public way to change anything
  # (PRD L215-L222; milestone 2 plan §2.1, E-16, E-17, EN-16, EN-17). One
  # entry per command (Transitions::Table), and one pipeline for all:
  #
  #   1. A transaction, read committed. WorkspaceLock takes the workspace
  #      row FOR UPDATE as its first statement and reads the clock in a
  #      second: at, shared by every event of the command.
  #   2. Idempotency.find: a stored row with the same request hash answers
  #      its outcome and nothing else runs; another hash is KeyReused.
  #   3. Timers.apply_due: every timer due on the target task and on what
  #      the calling seat holds, each through its own entry, before the
  #      command's own events (a review lease's end with the item it
  #      causes, SM-42, which commit whatever the command then does).
  #   4. The entry's refusals; Precedence picks the first by the registry.
  #      An entry may change rows of its own on a refusal (Entry#refused:
  #      a held start of a deploy gives its request back), never events.
  #      A seat waiting on its task's pending transition answers pending to
  #      every command the registry does not allow while pending (RE-4).
  #   5. At a row with a hook, Gate asks Gating, writes what it planned and
  #      decides: perform, wait (a pending transition, 202) or the hook's
  #      failed-gate effect (milestone 4 plan §2.1, rules 1 to 8).
  #   6. entry.perform changes rows and writes events through EventLog.
  #      SeatRestarts records recovery when the current run completed work.
  #      ReviewerEligibility.after_command looks at what the entry changed
  #      (milestone 4 plan SM-42). Finishing.after_command runs once after
  #      the outer command's outcome is decided, including refusals (AE-2).
  #      A comment cannot free a builder. Due timers already reconcile the
  #      leases they end, so the comment itself needs no Finishing pass.
  #      Usage bookkeeping, an unchanged name or order and a receipt
  #      ignored after Remove do not trigger either workspace check (CR-10, CR-14, CR-30, CR-31).
  #   7. Idempotency.store writes the commands row, for a refusal too, so
  #      the timer events of step 3 and the rule checks of step 5 commit
  #      with it (test 7, RE-7). A command whose key now names a pending
  #      transition (its own, or one run_as stored under it) answers
  #      pending, and its row is linked to the transition.
  #   8. Commit; CommandLog writes one line, with the time spent in Gate.
  #
  # A command the app runs (a timer, the sweep) has no caller and no key:
  # steps 2 and 7 are skipped.
  module Transitions
    # An id outside the caller's workspace: 404 not_found (IF-3, IN-13).
    class NotFound < StandardError; end

    # A seat's authenticated work token was replaced before the command.
    class Unauthenticated < StandardError; end

    # What the contract's shape rules refuse that a schema cannot say:
    # 422 invalid (IF-3), like a body that fails its schema.
    class Invalid < StandardError; end

    class << self
      # Tests only: a StandIn that answers apply instead of the pipeline.
      attr_accessor :stand_in

      # Runs one command and returns its Outcome. Raises
      # Idempotency::KeyReused, NotFound, Invalid, Table::UnknownCommand,
      # EventLog::InvalidEvent or ActiveRecord::RecordNotFound (an unknown
      # workspace); every one of them rolls the whole command back. The
      # rules engine's reads of the enabled rules are kept for the command
      # (Rules::Catalog.caching), as it holds the workspace lock throughout.
      def apply(request)
        return stand_in.apply(request) if stand_in

        Rules::Catalog.caching { run(request) }
      end

      # Runs another command's entry inside ctx's transaction, as requester
      # (a Seat, or the owner's User), with that requester's key and params:
      # how a planner's job result runs Complete contract as the planner,
      # with the result call's key (milestone 4 plan RE-6, §4 hand-over
      # table). It answers the command's outcome: :completed, :pending or
      # :refused.
      #
      # The entry's load and refusals (a pending answer among them, RE-4),
      # then its gate and perform, all as the requester
      # (Context#as_requester): its events carry the requester as actor and
      # key as command_id. When the gate waits, the transition is stored
      # under the requester and key, and the calling command, whose key it
      # is, answers pending (step 7).
      def run_as(ctx, command, requester:, key:, params:)
        requested = PendingTransitions::Requested.new(command: command.to_s, workspace_id: ctx.workspace.id,
          requester_kind: requester.is_a?(User) ? "owner" : "seat", requester_id: requester.id, command_key: key,
          params: params.to_h.deep_stringify_keys)
        ctx.as_requester(requested, cause_id: nil) do
          entry = Table.entry_for(command).new(command.to_s)
          entry.load(ctx)
          refusal = Precedence.first(refusals(ctx, entry))
          next :refused if refusal

          Gate.outcome(ctx, entry, Gate.call(ctx, entry)).outcome
        end
      end

      # Step 6 for an entry the gate lets through, at once or when its
      # pending transition completes: perform, then check its effects.
      def perform(ctx, entry, requested_at: ctx.at)
        first = ctx.events.length
        displayed = InboxChoiceChanges.before(ctx, entry.command)
        entry.perform(ctx)
        SeatRestarts.completed_work(ctx, entry.command, first_event: first, requested_at: requested_at)
        ReclaimWait.after_command(ctx, first_event: first)
        ReviewerEligibility.after_command(ctx, entry) unless credential_bookkeeping?(entry, ctx)
        ClaimRefusals.after_command(ctx, entry)
        InboxChoiceChanges.after(ctx, entry.command, displayed, first_event: first)
      end

      # Tests only: answers apply from the stand-in inside the block.
      def with_stand_in(stand_in)
        saved = self.stand_in
        self.stand_in = stand_in
        yield
      ensure
        self.stand_in = saved
      end

      private

      def run(request)
        entry_class = if request.command == "add_task" && request.caller_kind == "seat"
          Entries::CreateTask
        else
          Table.entry_for(request.command)
        end
        started = monotonic
        timing = { lock_wait: 0.0, writes: 0.0, gate: 0.0 }
        outcome = ActiveRecord::Base.transaction(requires_new: true) do
          ctx = context(request, timing)
          ReleasePermit.check! unless request.by_app?
          # Recheck under the same lock as local sign-out. A queued command
          # cannot start work after its earlier HTTP authentication expires.
          if ctx.workspace && !request.by_app? && !%w[create_owner sign_in sign_out].include?(request.command)
            # Commit expiry even when it is this check that refuses the command.
            next unless workspace_accessible_for?(request)
          end
          check_work_token(request)
          stored = Idempotency.find(request, at: ctx.at)
          next stored if stored

          AgentManagement.check_text!(request)
          Timers.apply_due(ctx)
          entry = entry_class.new(request.command)
          card_changed = HostedApps.card_refusal(ctx)
          if card_changed
            outcome = Outcome.refused(card_changed)
          elsif SolutionBinding.valid?(ctx)
            entry.load(ctx)
            refusal = Precedence.first(refusals(ctx, entry))
            entry.refused(ctx, refusal) if refusal
            AgentManagement.after_refusal(ctx, entry, refusal) if refusal
            outcome = refusal ? Outcome.refused(refusal) : gated(ctx, entry, timing)
            Finishing.after_command(ctx) unless independent_of_finishing?(entry, ctx)
            AgentTasks.after_command(ctx, outcome)
          else
            outcome = Outcome.refused(Refusal.new(code: "invalid_state"))
          end
          pending = PendingTransitions.for_request(request)
          outcome = Outcome.new(outcome: :pending) if pending && !outcome.refused?
          unless request.by_app?
            row = Idempotency.store(ctx, request, outcome)
            PendingTransitions.link(row, pending) if pending && outcome.outcome == :pending
          end
          timing[:writes] = ctx.write_seconds
          outcome
        end
        raise Tokens::WorkspaceLocked unless outcome

        CommandLog.write(request, outcome, lock_wait: timing[:lock_wait], writes: timing[:writes],
          total: monotonic - started, gate: timing[:gate])
        outcome
      end

      def workspace_accessible_for?(request)
        return Tokens.workspace_accessible?(request.workspace_id) unless request.owner_session_id

        session = Session.uncached do
          Session.find_by(id: request.owner_session_id, workspace_id: request.workspace_id, user_id: request.caller_id)
        end
        raise Unauthenticated, "Sign in with a valid bearer token" unless session&.expires_at

        Tokens.active_hosted_lease?(session)
      end

      # Token issuance and work share the workspace lock. This ensures a
      # restarted run cannot be credited for a replaced run's in-flight call.
      def check_work_token(request)
        return unless request.seat_token_hash && SeatRestarts::COMPLETED_WORK.key?(request.command)
        return if Tokens.current_seat_token?(request.caller_id, workspace_id: request.workspace_id, token_hash: request.seat_token_hash)

        raise Unauthenticated, "Sign in with a valid bearer token"
      end

      # A conversation never grants an action lease on unrelated work (FR-128/129).
      def independent_of_finishing?(entry, ctx)
        %w[add_comment post_chat_message start_mention reply_to_mention report_mention_cost fail_mention withdraw_mention ask_mention_again
          reply_to_agent_mention dismiss_agent_mention delete_chat_message mention_attempt_expiry report_mention_signed_out
          report_mention_limit].include?(entry.command) || credential_bookkeeping?(entry, ctx)
      end

      def credential_bookkeeping?(entry, ctx)
        case entry.command
        when "refresh_usage", "usage_read_due" then true
        when "report_request_result" then entry.usage_or_removed?
        when "report_reading" then !entry.capacity_restored
        when "rename_credential" then ctx.events.none? { |event| event.type == "credential.renamed" }
        when "set_spend_ceiling" then ctx.events.none? { |event| event.type == "credential.ceiling_changed" }
        when "reorder_credentials" then ctx.events.none? { |event| event.type == "credential.order_changed" }
        else false
        end
      end

      # The entry's refusals and pending: for a seat waiting on its task's
      # pending transition (RE-4), and for a gated command on a task that
      # already waits on another (L373).
      def refusals(ctx, entry)
        codes = entry.refusals(ctx)
        waits = PendingTransitions.blocks?(ctx, entry.command) ||
          (Precedence.first(codes).nil? && PendingTransitions.taken?(ctx, entry))
        waits ? codes + [ "pending" ] : codes
      end

      # Steps 5 and 6: the gate, timed (CommandLog's gate_ms), then what it
      # decided.
      def gated(ctx, entry, timing)
        gating = monotonic
        result = Gate.call(ctx, entry)
        timing[:gate] = monotonic - gating
        Gate.outcome(ctx, entry, result)
      end

      def context(request, timing)
        locking = monotonic
        if request.workspace_id
          workspace, at = WorkspaceLock.take(request.workspace_id)
        else
          workspace = nil
          at = WorkspaceLock.take_setup
        end
        timing[:lock_wait] = monotonic - locking
        Context.new(request: request, workspace: workspace, at: at)
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
