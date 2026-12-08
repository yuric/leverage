module Leverage
  # A seat's candidates (PRD L650-L703; milestone 3 plan §2.1 rules 1 to 4
  # and 8, HE-3, HE-4, HE-5, HE-35): the one reading of L672 every engine
  # package uses. It reads and writes nothing else; the commands call it
  # under the workspace lock and GET /v1/next outside one.
  #
  # A piece of work ("work" below) is a Task, a Review or nil. nil asks
  # only rule 2: the account a seat's run belongs on when it holds nothing.
  module Candidates
    module_function

    # Rule 1: every added credential that carries out work on a harness
    # (Providers.runnable, FR-061, FR-071: every login, and a token once its
    # provider's descriptor says it carries out work) whose position is at
    # or after the seat's own credential's, in position order, its own
    # first. A seat with no credential (one that connects on its own) has
    # none. An API token of a provider that carries out no work keeps its
    # place in the order but is no candidate (L672), and neither is a token
    # with no model or no per-run spend ceiling (FR-077, FR-082, ADR 0024
    # items 7 and 17).
    #
    # With work, keep only the candidates allowed by rule 3.
    def for(seat, work: nil, credentials: nil)
      return [] unless seat&.credential_id

      own = credentials ? credentials.find { |row| row.id == seat.credential_id } :
        Credential.find_by(id: seat.credential_id, workspace_id: seat.workspace_id)
      return [] unless own

      candidates = if credentials
        credentials.select do |candidate|
          candidate.position >= own.position && candidate.last_verified_at &&
            Providers.runnable.include?(candidate.provider) && candidate.runnable_token_settings?
        end
      else
        Credential.added.where(workspace_id: seat.workspace_id, provider: Providers.runnable)
          .where(position: own.position..).order(:position, :id).select(&:runnable_token_settings?)
      end
      allowed = AgentManagement.allowed_credential_ids(seat)
      candidates = candidates.select { |credential| allowed.include?(credential.id) } if allowed
      work ? candidates.select { |credential| passes_for_work?(seat, credential, work) } : candidates
    end

    # Rule 2: active and not limited at time at (HE-3). Nothing is written
    # when a reset time passes.
    def available?(credential, at)
      credential.state == "active" && !credential.limited?(at)
    end

    # The first candidate available at at that rule 3 keeps for work.
    # Returns the Credential, or nil.
    #
    # credentials: - the workspace's credentials in position order, read
    #                once for many seats (Candidates.for), or nil to read
    #                the seat's here.
    # review_facts: - when work is a Review, its Eligibility::ReviewFacts,
    #                whose task and provider rule answers rule 3 asks
    #                instead of reading them per credential (issue #369).
    # requirements: - when work is a Task, a BuildPreview::Requirements
    #                holding it, whose harness needs rule 3 asks instead of
    #                reading them per credential (finding SP-2).
    def first_available(seat, work, at, credentials: nil, review_facts: nil, requirements: nil)
      self.for(seat, credentials: credentials)
        .find { |credential| usable?(seat, credential, work, at, review_facts: review_facts, requirements: requirements) }
    end

    # Rule 4: after stopped, the first available candidate below it (rule
    # 3 applies); if there is none, the seat's own credential when that is
    # available; otherwise none. A candidate between the seat's own and
    # stopped is never taken here (L680, HE-4), and stopped never is.
    #
    # Returns the Credential, or nil.
    def next_after(seat, work, stopped, at)
      candidates = self.for(seat).reject { |credential| credential.id == stopped.id }
      below = candidates.find { |credential| credential.position > stopped.position && usable?(seat, credential, work, at) }
      return below if below

      own = candidates.find { |credential| credential.id == seat.credential_id }
      own if own && usable?(seat, own, work, at)
    end

    # The signed-in candidate rule 3 keeps for work whose limit ends first
    # after at: limited, with a reset time (HE-13: the hold names it). A
    # signed-out candidate's reset time is not one (rule 8).
    #
    # Returns the Credential, or nil.
    def earliest_reset(seat, work, at)
      self.for(seat)
        .select { |credential| credential.state == "active" && credential.limited?(at) && credential.limited_until }
        .select { |credential| passes_for_work?(seat, credential, work) }
        .min_by { |credential| [ credential.limited_until, credential.position ] }
    end

    # Rule 8 (HE-23): the due time of the credential hold of work's task.
    # The task's last effective time when a candidate rule 3 keeps is
    # available at at; otherwise the earliest reset among the signed-in
    # candidates rule 3 keeps, never before the task's last effective
    # time; nil when there is none (the hold then has an item).
    #
    # Returns a Time, or nil.
    def due_at(seat, work, at)
      return nil unless work

      last = last_effective_at(task_of(work)) || at
      return last if first_available(seat, work, at)

      reset = earliest_reset(seat, work, at)
      reset && [ reset.limited_until, last ].max
    end

    # Whether any of the seat's candidates that rule 3 keeps for work is
    # signed out (rule 6: the hold's reason is then credential_signed_out).
    # With no work, every candidate counts.
    def any_signed_out?(seat, work = nil)
      !signed_out_for(seat, work).nil?
    end

    # Whether credential is one of the seat's candidates and rule 3 keeps
    # it for work.
    def kept_for?(seat, credential, work)
      self.for(seat).any? { |candidate| candidate.id == credential.id } && passes_for_work?(seat, credential, work)
    end

    # The first signed-in candidate rule 3 keeps for work that is limited
    # at at with no reset time: what a credential hold with no due time
    # waits for when no candidate is signed out (HE-13).
    #
    # Returns the Credential, or nil.
    def limited_with_no_reset_for(seat, work, at)
      self.for(seat).find do |credential|
        credential.state == "active" && credential.limited?(at) && credential.limited_until.nil? &&
          passes_for_work?(seat, credential, work)
      end
    end

    # The first of the seat's candidates, in order, that is signed out and
    # that rule 3 keeps for work: the login a credential_signed_out hold
    # names (HE-12). A login the work passes over is never one: signing it
    # in would not let the work go on (PRD L670).
    #
    # Returns the Credential, or nil.
    def signed_out_for(seat, work)
      self.for(seat).find { |credential| credential.state == "signed_out" && passes_for_work?(seat, credential, work) }
    end

    # HE-5, FR-082: the model a run of the seat on credential uses. Within
    # the seat's provider group the seat's own, when the credential is of
    # the seat's provider or the model catalog lists the seat's model and
    # effort for the credential's provider; otherwise the credential's.
    # Empty is nil: the tool's own default.
    def model_for(seat, credential)
      (keeps_seat_choices?(seat, credential) ? seat.model : credential.model).presence
    end

    # HE-5, FR-082: the effort, by the same rule as the model.
    def effort_for(seat, credential)
      (keeps_seat_choices?(seat, credential) ? seat.effort : credential.effort).presence
    end

    # FR-082: a handoff within one provider group keeps the seat's model
    # and effort only when the catalog lists them for the target
    # credential's provider. Across a login and a token of one vendor the
    # model names differ, and a token always runs on a model, so an empty
    # seat model is kept only on the seat's own provider, and never on a
    # token: a seat connected to a token with no model of its own runs the
    # token's (ADR 0024 item 7).
    def keeps_seat_choices?(seat, credential)
      return false unless same_group?(seat, credential)
      return true if credential.nil?
      return true if credential.provider == seat.provider && !(credential.token? && seat.model.blank?)

      model = seat.model.presence
      return false unless model && ModelCatalog.models(credential.provider).include?(model)

      effort = seat.effort.presence
      effort.nil? || ModelCatalog.efforts(credential.provider, model).include?(effort)
    end

    # Whether credential is of the seat's provider group (L588: "the same
    # provider"). A seat with no credential is of its own provider's.
    def same_group?(seat, credential)
      credential.nil? || Providers.group(credential.provider) == Providers.group(seat.provider)
    end

    # HE-35: the cause of a wait_ready step that opens now for task:
    # "credential_limit" when at least one builder seat would be eligible
    # for the task if accounts were left out, none of those seats has an
    # available candidate for it, and none of their candidates that rule 3
    # keeps for it is signed out; else nil. A seat that connects on its own
    # always counts as having one. Callers ask after their own rows are
    # written, so a seat that has just let the task go holds nothing.
    #
    # It runs under the workspace lock (issue #379), so it reads the
    # builders, the workspace's credentials and the task's requirements
    # once, judges every builder's candidates in memory, and asks whether a
    # builder is eligible only until the answer is known: first among the
    # builders a candidate clears (any eligible one makes the answer nil),
    # then among the rest (any eligible one makes it credential_limit).
    def wait_cause(task, at)
      builders = Seat.where(workspace_id: task.workspace_id, role: Roles.roles_acting_as("builder"), enabled: true,
        paused: false, removed_at: nil).order(:created_at, :id).to_a
      return nil if builders.empty?

      credentials = Credential.where(workspace_id: task.workspace_id).order(:position, :id).to_a
      requirements = BuildPreview::Requirements.new(task.workspace_id, [ task.id ])
      cleared, waiting = builders.partition { |seat| clears_wait?(seat, task, at, credentials, requirements) }
      eligible = WaitEligibility.new(task, at, builders)
      return nil if cleared.any? { |seat| eligible.call(seat) }

      waiting.any? { |seat| eligible.call(seat) } ? "credential_limit" : nil
    end

    # Whether seat keeps task from waiting for a limit (HE-35): it connects
    # on its own, or one of its candidates rule 3 keeps for task is
    # available at at (first_available) or signed out (any_signed_out?).
    def clears_wait?(seat, task, at, credentials, requirements)
      return true if seat.credential_id.nil?

      self.for(seat, credentials: credentials).any? do |credential|
        (available?(credential, at) || credential.state == "signed_out") &&
          passes_for_work?(seat, credential, task, requirements: requirements)
      end
    end

    # What a claim asks of a builder besides its accounts (Eligibility,
    # L545), for one task and the builders wait_cause read: enabled, not
    # paused, not removed (that read), holding nothing with no approved
    # action waiting, standing for the task, the task's project running,
    # and not filtered out of the claim by gating. What every builder needs
    # is read once, on the first call; gating is asked once for every
    # builder (Gating.claimable_task_filters), the first time a seat passes
    # the other checks, so that no read grows with the builders.
    class WaitEligibility
      def initialize(task, at, builders)
        @task = task
        @at = at
        @builders = builders
      end

      def call(seat)
        read unless @read
        return false if @paused_project || @busy.include?(seat.id)
        return false unless Eligibility.claim_standing?(seat, @task, builders: @builders, reviewed: @reviewed)

        @filters ||= Gating.claimable_task_filters(seat_ids: @builders.map(&:id))
        !@filters.fetch(seat.id).excluded_task_ids.include?(@task.id)
      end

      private

      # Eligibility.idle_for_claim? for every builder: one that holds a
      # task or an open review (a General seat only while its lease is
      # live, or a claimed job whose run is live), or has a Finishing task
      # waiting for it (Finishing.waiting_for), is busy.
      def read
        @read = true
        @paused_project = @task.project_id && Project.where(id: @task.project_id, paused: true).exists?
        return if @paused_project

        workspace_id = @task.workspace_id
        ids = @builders.map(&:id)
        general = @builders.select { |seat| seat.role == "general" }.map(&:id).to_set
        @busy = Set.new
        [ [ Task.where(workspace_id: workspace_id, holder_seat_id: ids), :holder_seat_id ],
          [ Review.where(workspace_id: workspace_id, reviewer_seat_id: ids, verdict: nil), :reviewer_seat_id ] ]
          .each do |scope, column|
            live = Arel.sql(scope.klass.sanitize_sql_array([ "(lease_due_at IS NULL OR lease_due_at > ?)", @at ]))
            scope.pluck(column, live).each { |seat_id, alive| @busy << seat_id if alive || !general.include?(seat_id) }
          end
        @busy.merge(Jobs.live_held_by(workspace_id, general.to_a, @at).pluck(:claimed_by_seat_id)) if general.any?
        @busy.merge(Finishing.waiting_scope(Task.where(workspace_id: workspace_id, builder_seat_id: ids)).pluck(:builder_seat_id))
        reviewed = if general.any?
          Event.where(workspace_id: workspace_id, task_id: @task.id, type: "review.started", actor_kind: "seat", actor_id: ids)
            .distinct.pluck(:actor_id).to_set
        end
        @reviewed = ->(seat, _task) { reviewed&.include?(seat.id) || false }
      end
    end

    # Rule 2 and rule 3 together.
    def usable?(seat, credential, work, at, review_facts: nil, requirements: nil)
      available?(credential, at) &&
        passes_for_work?(seat, credential, work, review_facts: review_facts, requirements: requirements)
    end

    # Rule 3: for one piece of work, a credential of another provider group
    # whose strength rank is below the task's minimum is passed over (a
    # credential with no rank has none); for a review, so is one the
    # provider rule refuses (Gating.provider_allowed?, HE-41), and, for a
    # General seat, one whose harness cannot review (GA-9, FR-063). For a
    # task, one whose harness cannot act while the task has an approved
    # outward action, and one whose harness cannot run commands while the
    # task has a build criterion still to pass (FR-072).
    #
    # requirements: - a BuildPreview::Requirements holding the task, so a
    #                 task's harness needs are read once for many seats.
    # review_facts: - an Eligibility::ReviewFacts of work, a Review: its
    #                 task and the provider rule's answers, read once for
    #                 many seats.
    def passes_for_work?(seat, credential, work, requirements: nil, review_facts: nil)
      return true unless work

      # Facts made for another review, or given with work that is not a
      # review, are not this work's answers: read them afresh.
      review_facts = nil unless work.is_a?(Review) && review_facts&.task&.id == work.task_id
      task = review_facts ? review_facts.task : task_of(work)
      minimum = task.minimum_strength_rank
      rank = credential.strength_rank
      return false if minimum && rank && rank < minimum && !same_group?(seat, credential)
      return harness_does?(credential, task, requirements) unless work.is_a?(Review)

      return false if seat.role == "general" && Providers.cannot_review?(credential.provider)
      return review_facts.provider_allowed?(credential.provider) if review_facts

      Gating.provider_allowed?(task_id: task.id, provider: credential.provider)
    end

    # The outward action states in which the action is approved and still
    # to be carried out by the builder (registry action_states).
    ACTING_STATES = %w[approved started].freeze

    # FR-072: whether the credential's harness can do what the task needs
    # of its builder: act for an approved outward action, and run commands
    # for a build criterion that has not passed.
    def harness_does?(credential, task, requirements)
      acts = Providers.acts?(credential.provider)
      runs_commands = Providers.runs_commands?(credential.provider)
      return true if acts && runs_commands
      if requirements
        return (acts || !requirements.acts.include?(task.id)) && (runs_commands || !requirements.commands.include?(task.id))
      end
      return false if !acts && Action.where(workspace_id: task.workspace_id, task_id: task.id, state: ACTING_STATES).exists?

      runs_commands || !Criterion.where(workspace_id: task.workspace_id, task_id: task.id, kind: "build", removed_at: nil)
        .where.not(state: "passed").exists?
    end

    def task_of(work) = work.is_a?(Review) ? Task.find(work.task_id) : work

    def last_effective_at(task)
      Event.where(workspace_id: task.workspace_id, task_id: task.id).maximum(:effective_at)
    end

    private_class_method :usable?, :keeps_seat_choices?, :harness_does?, :task_of, :last_effective_at,
      :clears_wait?
  end
end
