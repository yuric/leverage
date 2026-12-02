module Leverage
  module Reads
    module Analytics
      # The names and titles the figures show (FR-168), looked up by id in
      # one statement per kind and kept for the read: a seat's and a
      # project's name, a rule's current version's name, a task's title, a
      # credential's name. A removed seat or rule is marked removed; a
      # credential whose row is gone is "Removed credential", with no name,
      # since no event carries it; a task or project whose content the owner
      # deleted has a null title or name and content_deleted true. Never an
      # account email, a prompt, notes or details.
      class Names
        def initialize(workspace_id)
          @workspace_id = workspace_id
          @seats = {}
          @projects = {}
          @rules = {}
          @tasks = {}
          @credentials = {}
        end

        # AnalyticsSeatRef. A seat row is never deleted; one missing reads
        # as removed with no name.
        def seats(ids)
          load(@seats, ids) do |missing|
            Seat.where(workspace_id: @workspace_id, id: missing).pluck(:id, :name, :removed_at)
              .to_h { |id, name, removed_at| [ id, { seat_id: id, name: name, removed: !removed_at.nil? } ] }
          end
          ->(id) { @seats.fetch(id) { { seat_id: id, name: nil, removed: true } } }
        end

        def seat(id) = seats([ id ]).call(id)

        # AnalyticsProjectRef, No project for nil.
        def projects(ids)
          load(@projects, ids) do |missing|
            Project.where(workspace_id: @workspace_id, id: missing).pluck(:id, :name, :content_deleted_at)
              .to_h { |id, name, deleted| [ id, { project_id: id, name: (name.presence unless deleted), content_deleted: !deleted.nil? } ] }
          end
          lambda do |id|
            next { project_id: nil, name: nil, content_deleted: false } if id.nil?

            @projects.fetch(id) { { project_id: id, name: nil, content_deleted: true } }
          end
        end

        def project(id) = projects([ id ]).call(id)

        # AnalyticsRuleRef: the name of its current version.
        def rules(ids)
          load(@rules, ids) do |missing|
            Rule.where(workspace_id: @workspace_id, id: missing)
              .joins("JOIN rule_versions ON rule_versions.rule_id = rules.id AND rule_versions.version = rules.current_version")
              .pluck(:id, "rule_versions.name", :removed_at)
              .to_h { |id, name, removed_at| [ id, { rule_id: id, name: name, removed: !removed_at.nil? } ] }
          end
          ->(id) { @rules.fetch(id) { { rule_id: id, name: nil, removed: true } } }
        end

        def rule(id) = rules([ id ]).call(id)

        # AnalyticsTaskRef: its current project and its title, null when its
        # content was deleted (FR-168).
        def tasks(ids)
          load(@tasks, ids) do |missing|
            Task.where(workspace_id: @workspace_id, id: missing).pluck(:id, :project_id, :title, :content_deleted_at, :state)
              .to_h do |id, project_id, title, deleted, state|
                [ id, { ref: { task_id: id, project_id: project_id, title: (title.presence unless deleted),
                               content_deleted: !deleted.nil? }, state: state } ]
              end
          end
          ->(id) { @tasks.fetch(id).fetch(:ref) }
        end

        def task(id) = tasks([ id ]).call(id)
        def task_state(id) = @tasks.fetch(id).fetch(:state)

        # AnalyticsCredentialRef for the credential recorded for a piece of
        # work: nil is an agent that connects on its own (no credential),
        # an id with no row a removed credential.
        def credentials(ids)
          load(@credentials, ids.compact) do |missing|
            Credential.where(workspace_id: @workspace_id, id: missing).pluck(:id, :name).to_h do |id, name|
              [ id, { source: "credential", credential_id: id, name: name } ]
            end
          end
          lambda do |id|
            next { source: "self_connected", credential_id: nil, name: nil } if id.nil?

            @credentials.fetch(id) { { source: "removed_credential", credential_id: id, name: nil } }
          end
        end

        def credential(id) = credentials([ id ]).call(id)

        private

        # Loads the ids not cached yet with the block, which answers id =>
        # value for those it finds.
        def load(cache, ids)
          missing = ids.compact.uniq.reject { |id| cache.key?(id) }
          cache.merge!(yield(missing)) if missing.any?
          cache
        end
      end
    end
  end
end
