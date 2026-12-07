module Leverage
  module Rules
    # The providers that have built a task (PRD L448, L690; milestone 4
    # plan §2.1, RD-50), read from the log: the provider of every
    # credential recorded as doing its build work, in task.claimed and in
    # each credential.switched of the build work (one that names neither a
    # review nor a job), and the provider of every seat that held it with
    # no credential (task.claimed with no credential, or a fresh lease given
    # to a seat that connects on its own). A provider counts as its group: a
    # login and an API token of one vendor are one provider, and OpenRouter
    # is its own (L448, the registry's credential_providers). It reads only.
    #
    # A credential the owner removed keeps its place: Remove deletes the
    # credentials row (CR-32) and no event names a provider, so its
    # provider is read from the run_add_checks request of the Add that
    # added it, whose params name the provider and which Remove keeps.
    module ProviderRecord
      # Events that give a builder a lease on a task besides task.claimed:
      # each names the seat in lease_seat_id.
      LEASE_GRANTS = %w[review.failed hold.closed task.returned_for_rework].freeze

      module_function

      # The provider groups that have built the task, in the order they
      # first did; none for a task no builder held, or no task.
      #
      # Returns an Array of Strings.
      def groups(task_id)
        task = Task.find_by(id: task_id)
        task ? groups_by_task([ task ]).fetch(task.id) : []
      end

      # groups for each of tasks (Task rows), read in a fixed number of
      # statements however many there are: what claim-next asks of every
      # open review under the workspace lock (issue #369).
      #
      # Returns a Hash of task id to an Array of Strings.
      def groups_by_task(tasks)
        return {} if tasks.empty?

        built = builders(tasks)
        credential_ids = built.values.flat_map(&:first).uniq
        seat_ids = built.values.flat_map { |entry| entry[1] }.uniq
        providers = Credential.where(id: credential_ids).pluck(:id, :provider).to_h
        removed = credential_ids - providers.keys
        providers = tasks.map(&:workspace_id).uniq
          .reduce({}) { |found, workspace_id| found.merge(removed_providers(workspace_id, removed)) }.merge(providers)
        seats = Seat.where(id: seat_ids).pluck(:id, :provider, :credential_id).to_h { |id, *rest| [ id, rest ] }
        adders = AgentManagement.adder_providers(built.values.flat_map(&:last).uniq)
        tasks.to_h do |task|
          task_credentials, task_seats, task_builders = built.fetch(task.id)
          own = task_seats.filter_map do |seat_id|
            provider, credential_id = seats[seat_id]
            provider if credential_id.nil?
          end
          # FR-208 (proposed): the provider of the seat that added a past
          # holder counts as having built the task.
          added = task_builders.filter_map { |seat_id| adders[seat_id] }
          [ task.id, (task_credentials.filter_map { |id| providers[id] } + own + added).map { |provider| Providers.group(provider) }.uniq ]
        end
      end

      # The credentials that did each task's build work, and the seats given
      # a builder lease on it with no credential named, in log order: a
      # Hash of task id to [credential ids, seat ids, every builder seat id]
      # (the last for FR-208, proposed). A seat that did build
      # work on a credential is not among the seat ids, whatever lease it
      # holds later: Remove clears a removed seat's credential_id, so the
      # seat row cannot say it had one, and its provider may since have
      # changed (V116). This relies on a seat's kind never changing: a seat
      # that connects on its own never gets a login and an app-run seat never
      # loses one (api/lib/leverage/transitions/entries/change_seat.rb,
      # load_login: 422 invalid for either). Were that allowed, a seat that
      # built with no credential could be dropped here, or one that built on
      # a credential be counted by its row, so a change must fail a test
      # (provider_record_removed_credential_test.rb) rather than under-count.
      def builders(tasks)
        built = tasks.to_h { |task| [ task.id, [ [], [] ] ] }
        credentialed = Hash.new { |hash, task_id| hash[task_id] = [] }
        tasks.group_by(&:workspace_id).each do |workspace_id, of_workspace|
          Event.where(workspace_id: workspace_id, task_id: of_workspace.map(&:id),
            type: [ Leases::BUILDER_GRANT, "credential.switched", *LEASE_GRANTS ]).order(:seq).each do |event|
            credential_ids, seat_ids = built.fetch(event.task_id)
            payload = event.payload
            case event.type
            when Leases::BUILDER_GRANT
              if payload["credential_id"]
                credential_ids << payload["credential_id"]
                credentialed[event.task_id] << payload["seat_id"]
              else
                seat_ids << payload["seat_id"]
              end
            when "credential.switched"
              if payload["review_id"].nil? && payload["job_id"].nil?
                credential_ids << event.subject_id
                credentialed[event.task_id] << payload["seat_id"]
              end
            else
              seat_ids << payload["lease_seat_id"] if payload["lease_seat_id"]
            end
          end
        end
        built.to_h do |task_id, (credential_ids, seat_ids)|
          [ task_id, [ credential_ids.uniq, seat_ids.uniq - credentialed[task_id], (seat_ids + credentialed[task_id]).uniq ] ]
        end
      end

      # A run_add_checks result whose every check passed, at least one: the
      # report after which credential.added is written. The state alone is
      # not enough, as an earlier version could finish a request with a
      # failed check.
      PASSED_ADD_CHECKS = <<~SQL.squish.freeze
        state = 'finished' AND params ? 'provider' AND result->>'outcome' = 'finished'
        AND CASE WHEN jsonb_typeof(result->'checks') IS DISTINCT FROM 'array' THEN false
          WHEN jsonb_array_length(result->'checks') = 0 THEN false
          ELSE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(result->'checks') AS checks(item)
            WHERE checks.item->'passed' IS DISTINCT FROM 'true'::jsonb) END
      SQL

      # The provider of each credential id with no credentials row, from
      # the run_add_checks request whose checks passed, the one that added
      # it. A failed Add of a token deletes its row and frees its id, so an
      # id can also carry a failed request of another provider; that request
      # is never read.
      def removed_providers(workspace_id, credential_ids)
        return {} if credential_ids.empty?

        HelperRequest.where(workspace_id: workspace_id, kind: "run_add_checks", credential_id: credential_ids)
          .where(PASSED_ADD_CHECKS).order(:finished_at, :id)
          .pluck(:credential_id, Arel.sql("params->>'provider'")).to_h
      end

      private_class_method :builders, :removed_providers
    end
  end
end
