module Leverage
  module Reads
    # Export workspace (FR-085): a portable, readable copy of the owner's
    # projects and tasks, read in one snapshot. It is built from content
    # columns only, so it never carries a token, a token hash, a session, a
    # credential, a Keychain reference, the helper's records or an event
    # payload. A project or task whose content was deleted (DB-42) is left
    # out and only counted.
    module WorkspaceExport
      FORMAT = "leverage-workspace-export".freeze
      FORMAT_VERSION = 3
      OWNER = "Owner".freeze
      APP = "Leverage".freeze

      module_function

      def call(workspace_id)
        Snapshot.call(workspace_id) do |as_of_seq|
          projects = Project.where(workspace_id: workspace_id).order(:created_at, :id).to_a
          tasks = Task.where(workspace_id: workspace_id).order(:created_at, :id).to_a
          kept_projects = projects.select { |project| project.content_deleted_at.nil? }
          kept_tasks = tasks.select { |task| task.content_deleted_at.nil? }
          exported_at = TaskTimeline.database_now

          names = Seat.where(workspace_id: workspace_id).pluck(:id, :name).to_h
          labels = Labels.ordered(Labels.active(workspace_id))

          { format: FORMAT, format_version: FORMAT_VERSION, exported_at: Shapes.time(exported_at), as_of_seq: as_of_seq,
            projects: export_projects(workspace_id, kept_projects),
            tasks: export_tasks(workspace_id, kept_tasks, names),
            labels: labels.map { |label| Shapes.workspace_label(label) }, views: export_views(workspace_id, labels, names),
            chat: export_chat(workspace_id, names),
            deleted_projects: projects.size - kept_projects.size, deleted_tasks: tasks.size - kept_tasks.size }
        end
      end

      def export_projects(workspace_id, projects)
        ids = projects.map(&:id)
        briefs = BriefEntry.where(workspace_id: workspace_id, project_id: ids).order(:position).group_by(&:project_id)
        imaginarium_id = Workspace.where(id: workspace_id).pick(:imaginarium_project_id)
        projects.map do |project|
          { id: project.id, name: project.name.to_s, goal: project.goal.to_s, imaginarium: project.id == imaginarium_id,
            created_at: Shapes.time(project.created_at),
            **(project.has_attribute?(:build_commands) && project.build_commands.present? ? { build_commands: project.build_commands } : {}),
            brief: briefs.fetch(project.id, []).map { |entry| { kind: entry.kind, text: entry.text.to_s } } }
        end
      end

      def export_views(workspace_id, labels, names)
        live_labels = labels.map(&:id).to_set
        SavedView.where(workspace_id: workspace_id).order(:position, :id).map do |view|
          ids = view.filters.values_at("agent_ids", "delegate_seat_ids").flatten.compact.map(&:downcase).uniq
          agents = ids.filter_map { |id| { id: id, name: names.fetch(id) } if names.key?(id) }
          Shapes.saved_view(view).merge(missing_label_ids: SavedViews.missing_label_ids(view, live_labels), filter_agents: agents)
        end
      end

      def export_chat(workspace_id, names)
        ChatMessage.where(workspace_id: workspace_id, deleted_at: nil).order(:created_at, :id).map do |row|
          { id: row.id, author_kind: row.author_kind, author_seat_id: row.author_seat_id,
            author_name: Chat.author_name(row.author_kind, names[row.author_seat_id]),
            created_at: Shapes.time(row.created_at), text: row.text, task_id: row.task_id }
        end
      end

      def export_tasks(workspace_id, tasks, names)
        ids = tasks.map(&:id)
        scope = { workspace_id: workspace_id, task_id: ids }
        criteria = Criterion.where(scope).where(removed_at: nil).order(:position, :id).group_by(&:task_id)
        evidence = Evidence.where(workspace_id: workspace_id, criterion_id: criteria.values.flatten.map(&:id))
          .where.not(value: nil).order(:created_at, :id).group_by(&:criterion_id)
        actions = Action.where(scope).order(:position, :id).group_by(&:task_id)
        live = HostedApps.live_app_ids(workspace_id, actions.values.flatten)
        questions = ::Question.where(scope).order(:asked_at, :id).group_by(&:task_id)
        comments = Comment.with_content.where(scope).order(:created_at, :id).group_by(&:task_id)
        reviews = Review.where(scope).order(:round, :created_at, :id).group_by(&:task_id)
        events = Event.where(scope).order(:seq).group_by(&:task_id)
        labels = Labels.by_task(workspace_id, ids)
        tags = TaskTags.new(workspace_id, tasks)
        summaries = TaskRuns.export_summaries(workspace_id, ids)

        tasks.map do |task|
          { id: task.id, project_id: task.project_id, title: task.title.to_s, details: task.details.to_s,
            work_reference: task.work_reference.presence, state: task.state, priority: task.priority, round: task.round,
            imaginarium_entry_id: task.imaginarium_entry_id, delegate_seat_id: task.delegate_seat_id,
            delegate_name: names.fetch(task.delegate_seat_id, task.delegate_seat_id),
            **(summaries[task.id] ? { commit_summaries: summaries[task.id] } : {}),
            tags: tags.export(task.id), label_ids: labels.fetch(task.id, []).map(&:id),
            created_at: Shapes.time(task.created_at), updated_at: Shapes.time(task.updated_at),
            criteria: criteria.fetch(task.id, []).map { |row| criterion(row, evidence.fetch(row.id, [])) },
            actions: actions.fetch(task.id, []).map { |row| action(row, live) },
            questions: questions.fetch(task.id, []).map { |row| question(row, names) },
            comments: comments.fetch(task.id, []).map { |row| comment(row, names) },
            reviews: reviews.fetch(task.id, []).map { |row| review(row, names) },
            timeline: events.fetch(task.id, []).map { |row| event(row, names) } }
        end
      end

      def criterion(row, evidence)
        { position: row.position, kind: row.kind, text: row.text.to_s, state: row.state, passed_at: Shapes.time(row.passed_at),
          evidence: evidence.map { |item| { kind: item.kind, value: item.value.to_s, created_at: Shapes.time(item.created_at) } } }
      end

      # Version 3 (FR-085): a deploy's app address while its app is live
      # (HostedApps.live_app?), null once it is removed, and the identifier
      # of its latest push grant; both null on any other action. Neither is
      # a secret; the grant's registry credentials are never stored.
      def action(row, live)
        { position: row.position, kind: row.kind, description: row.description.to_s, state: row.state,
          app_address: (row.app_address if live.include?(row.id)), grant_id: row.grant_id }
      end

      def question(row, names)
        { text: row.text.to_s, assumption: row.assumption.presence, blocking: row.blocking, outcome: row.outcome,
          answer: row.answer, basis: row.basis, asked_by: names.fetch(row.asking_seat_id, ""),
          asked_at: Shapes.time(row.asked_at), answered_at: Shapes.time(row.answered_at) }
      end

      def comment(row, names)
        { author_kind: row.author_kind, author: row.author_kind == "owner" ? OWNER : names.fetch(row.author_seat_id, ""),
          text: row.text, created_at: Shapes.time(row.created_at) }
      end

      def review(row, names)
        { round: row.round, handoff_note: row.handoff_note, reviewer: row.reviewer_seat_id && names[row.reviewer_seat_id],
          verdict: row.verdict, notes: row.notes, created_at: Shapes.time(row.created_at) }
      end

      def event(row, names)
        actor = case row.actor_kind
        when "owner" then OWNER
        when "seat" then names.fetch(row.actor_id, "")
        else APP
        end
        { seq: row.seq, at: Shapes.time(row.at), type: row.type, actor_kind: row.actor_kind, actor: actor }
      end
    end
  end
end
