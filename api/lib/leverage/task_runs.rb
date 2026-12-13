module Leverage
  # Run transcripts (PRD FR-199 to FR-204): the one module that writes
  # task_runs and task_run_entries. A run is one seat's work on a task on
  # one credential, from its claim, fresh lease or start until it ends; its
  # entries are Leverage's own copy of what the run did. Neither is in the
  # event log: nothing here writes an event, and the task's state, lease,
  # holds and handoff are left as they are (FR-204).
  #
  # Every write happens inside a command, under the workspace lock it
  # holds, so two writers never race for a run; the unique indexes on
  # (task_id, position) and (task_id, seat_id, run_key) back that up.
  #
  # A run's key says which start it belongs to: "run:<run_started_at>" for
  # a seat the app runs whose run has started (SeatRuns.issue_token sets
  # run_started_at), else "lease:<id of the event that granted the
  # lease>". A retried claim, lease or start finds its run by that key, or
  # takes over a run that never recorded anything (ensure).
  module TaskRuns
    # A run stores at most this many entries (FR-200).
    MAX_ENTRIES = 500
    SUMMARY_PREFIX = "Ready to commit\n".freeze
    # The events that end a run for a limit or a sign-out.
    INTERRUPTIONS = { "credential.limit_reached" => "limit", "credential.signed_out" => "signed_out" }.freeze
    # The work a credential event may name besides a task: such a run is a
    # review's, a job's or a mention's, never a builder's run on the task.
    OTHER_WORK = %w[review_id job_id mention_attempt_id].freeze

    module_function

    # Called by Transitions::Context#emit for every event. A run whose seat
    # no longer holds the task ends (lost); a claim (task.claimed) or a
    # fresh lease (an event naming lease_seat_id) makes sure the seat has a
    # run on the task; a limit or a sign-out met by a builder's run on a
    # task ends that run.
    def on_event(ctx, event)
      return unless recording?
      return interrupted(ctx, event) if INTERRUPTIONS.key?(event.type)
      return unless event.task_id

      lost(ctx, event)

      payload = event.payload || {}
      claim = event.type == Leases::BUILDER_GRANT
      seat_id = claim ? value(payload, "seat_id") : value(payload, "lease_seat_id")
      return unless seat_id

      task = Task.find_by(id: event.task_id, workspace_id: event.workspace_id)
      seat = Seat.find_by(id: seat_id, workspace_id: event.workspace_id)
      return unless task && seat

      recorded = claim ? value(payload, "credential_id") : task.credential_id
      credential_id = seat.credential_id && (recorded || SeatRuns.run_credential_id(seat))
      ensure_run(ctx, task: task, seat: seat, credential_id: credential_id, key: key_for(seat, event.id),
        grant_id: event.id, claim: claim)
    end

    # SeatRuns.issue_token: a start that continues a task the seat holds
    # (its params name task_id) begins a run there, on the start's
    # credential, keyed by the run's new start time.
    def on_start(ctx, seat, start)
      return unless recording?
      task_id = start.params.is_a?(Hash) && start.params["task_id"]
      return unless task_id

      task = Task.find_by(id: task_id, workspace_id: seat.workspace_id, holder_seat_id: seat.id, state: %w[working finishing])
      return unless task

      ensure_run(ctx, task: task, seat: seat, credential_id: start.credential_id || seat.credential_id,
        key: key_for(seat, nil))
    end

    # The seat's run on the task under key, made if there is none:
    #
    # - the seat's latest run under that key is the answer (a retried
    #   start, or a fresh lease the run goes on under), unless the seat
    #   claims the task again (claim), or a lease is granted (grant_id)
    #   after that run ended or after a later run of the task: then a new
    #   run starts, keyed "<key>/lease:<grant_id>". A retried claim command
    #   answers its stored result and grants nothing again, so every claim
    #   here is a new one, and its runner records from position 0;
    # - else the task's latest run, when it is the seat's, on the same
    #   credential, with no entry, no provider thread id and no
    #   interruption, takes the new key (FR-199: a duplicate start);
    # - else every run of the task still open ends now, and a new run
    #   starts, numbered after the task's last.
    #
    # Returns the TaskRun.
    def ensure_run(ctx, task:, seat:, credential_id:, key:, grant_id: nil, claim: false)
      runs = TaskRun.where(workspace_id: task.workspace_id, task_id: task.id)
      found = under_key(runs, seat, key)
      again = found && grant_id && (claim || found.ended_at || runs.where("position > ?", found.position).exists?)
      return found if found && !again

      key = "#{key}/lease:#{grant_id}" if found

      latest = runs.order(:position).last
      if latest && retried_start?(latest, seat, credential_id)
        latest.update!(run_key: key, updated_at: ctx.at)
        return latest
      end

      runs.where(ended_at: nil).update_all(ended_at: ctx.at, updated_at: ctx.at)
      credential = credential_id && Credential.find_by(id: credential_id, workspace_id: task.workspace_id)
      own = seat.credential_id.present?
      TaskRun.create!(workspace_id: task.workspace_id, task_id: task.id, seat_id: seat.id, credential_id: credential_id,
        provider: credential&.provider || seat.provider,
        model: credential ? Candidates.model_for(seat, credential) : seat.model.presence,
        position: runs.maximum(:position).to_i + 1, run_key: key, started_at: ctx.at,
        transcript_state: own ? "recording" : "unavailable", unavailable_reason: (own ? nil : "connects_on_its_own"),
        created_at: ctx.at, updated_at: ctx.at)
    end

    # The key of the seat's current run on the task, or nil when the seat
    # has no lease on it.
    def current_key(task, seat)
      return key_for(seat, nil) if seat.credential_id && seat.run_started_at

      lease = Briefing.lease_event(task, seat: seat)
      lease && key_for(seat, lease.id)
    end

    # The seat's current run on the task, made when it is missing (a run
    # that began before this module recorded runs). nil when the seat has
    # no lease on the task.
    def current(ctx, task, seat)
      key = current_key(task, seat)
      return nil unless key

      credential_id = seat.credential_id && (task.credential_id || SeatRuns.run_credential_id(seat))
      ensure_run(ctx, task: task, seat: seat, credential_id: credential_id, key: key)
    end

    # Adds entries to the run's transcript (FR-200, FR-203). An entry
    # whose position is stored already is ignored, so a retry adds nothing
    # twice; one past the run's 500th place is dropped and the run is
    # marked truncated. thread_id, when given, is stored. state complete
    # marks the transcript finished unless it is truncated; truncated
    # stays.
    #
    # entries - Hashes with string keys position, kind, text, truncated,
    #           recorded_at (a String or a Time).
    #
    # Returns the TaskRun, reloaded.
    def record(ctx, run, entries:, thread_id: nil, state: nil)
      stored = TaskRunEntry.where(task_run_id: run.id).pluck(:position).to_set
      fresh = entries.reject { |entry| stored.include?(entry.fetch("position")) }.uniq { |entry| entry.fetch("position") }
      kept = fresh.select { |entry| entry.fetch("position") < MAX_ENTRIES }.first([ MAX_ENTRIES - stored.size, 0 ].max)
      dropped = kept.size < fresh.size
      unless kept.empty?
        TaskRunEntry.insert_all(kept.map { |entry| entry_row(ctx, run, entry) }, unique_by: %i[task_run_id position])
      end

      changes = { updated_at: ctx.at }
      changes[:provider_thread_id] = thread_id if thread_id
      if dropped || state == "truncated"
        changes[:transcript_state] = "truncated"
      elsif state == "complete" && run.transcript_state != "truncated"
        changes[:transcript_state] = "complete"
      end
      run.update!(changes)
      run.reload
    end

    # Delete content (FR-204): the task's transcripts go with its other
    # content. The runs stay, since they hold no content; their provider
    # thread ids are cleared, and a run that had entries says truncated:
    # what it recorded is no longer stored. The stored answers of earlier
    # Record transcript calls lose the thread id and ready to commit notes too.
    def delete_content(ctx, task)
      return unless recording?

      runs = TaskRun.where(workspace_id: task.workspace_id, task_id: task.id)
      emptied = TaskRunEntry.where(task_run_id: runs.select(:id)).distinct.pluck(:task_run_id)
      TaskRunEntry.where(task_run_id: runs.select(:id)).delete_all
      runs.where(id: emptied).update_all(transcript_state: "truncated", updated_at: ctx.at)
      runs.where.not(provider_thread_id: nil).update_all(provider_thread_id: nil, updated_at: ctx.at)
      Command.where(workspace_id: task.workspace_id, command: "record_transcript", outcome: "completed")
        .where("result -> 'run' ->> 'task_id' = ?", task.id)
        .update_all("result = jsonb_set(result #- '{run,commit_summaries}', '{run,provider_thread_id}', 'null'::jsonb)")
    end

    # --- reads ------------------------------------------------------------

    # The task's runs in the contract's TaskRun shape, oldest first.
    #
    # audience - :seat or :owner, which transcript path each run carries.
    def for_task(task, audience, include_summaries: true)
      return [] unless recording?

      runs = TaskRun.where(workspace_id: task.workspace_id, task_id: task.id).order(:position).to_a
      counts = TaskRunEntry.where(task_run_id: runs.map(&:id)).group(:task_run_id).count
      last = runs.last&.position
      summaries = include_summaries ? commit_summaries(runs.map(&:id)) : {}
      runs.map do |run|
        shape(run, audience, entry_count: counts.fetch(run.id, 0), later: run.position != last, summaries: summaries[run.id])
      end
    end

    # A builder's Previous runs (FR-201): every run of the task but the
    # seat's current one, oldest first. The briefing and claim receipt carry
    # only transcript metadata. The holder reads the notes separately.
    def previous_for(task, seat, audience)
      return [] unless recording?

      key = current_key(task, seat)
      current = key && under_key(TaskRun.where(workspace_id: task.workspace_id, task_id: task.id), seat, key)
      for_task(task, audience, include_summaries: false).reject { |run| run.fetch("id") == current&.id }
    end

    # The contract's TaskRunTranscript for one run of the task, or nil when
    # the run is not the task's.
    def transcript(task, run_id, audience)
      run = TaskRun.find_by(id: run_id, workspace_id: task.workspace_id, task_id: task.id)
      return nil unless run

      entries = TaskRunEntry.where(task_run_id: run.id).order(:position).to_a
      { "run" => shape(run, audience, entry_count: entries.size), "entries" => entries.map { |entry| entry_shape(entry) } }
    end

    # A run in the contract's TaskRun shape. A run that has ended (it has
    # an end time, or a later run of the task exists) with no entry while
    # it still says recording is answered unavailable, not_recorded
    # (FR-203).
    def shape(run, audience, entry_count: nil, later: nil, summaries: commit_summaries([ run.id ])[run.id])
      count = entry_count || TaskRunEntry.where(task_run_id: run.id).count
      later = TaskRun.where(task_id: run.task_id).where("position > ?", run.position).exists? if later.nil?
      state = run.transcript_state
      reason = run.unavailable_reason
      state, reason = "unavailable", "not_recorded" if state == "recording" && count.zero? && (run.ended_at || later)
      { "id" => run.id, "task_id" => run.task_id, "position" => run.position, "seat_id" => run.seat_id,
        "credential_id" => run.credential_id, "provider" => run.provider, "model" => run.model,
        "started_at" => time(run.started_at), "interruption" => run.interruption,
        "interruption_event_id" => run.interruption_event_id, "ended_at" => time(run.ended_at),
        "provider_thread_id" => run.provider_thread_id, "transcript_state" => state, "unavailable_reason" => reason,
        **(summaries ? { "commit_summaries" => summaries } : {}),
        "entry_count" => count, "transcript_path" => path(run, audience) }
    end

    # Export only the ready to commit notes, in run order, without any
    # credential, provider thread or other transcript material.
    def export_summaries(workspace_id, task_ids)
      return {} unless recording? && BuildCommands.enabled?

      runs = TaskRun.where(workspace_id: workspace_id, task_id: task_ids).order(:position).pluck(:id, :task_id)
      notes = commit_summaries(runs.map(&:first))
      runs.each_with_object({}) do |(id, task_id), grouped|
        (grouped[task_id] ||= []).concat(notes[id]) if notes.key?(id)
      end
    end

    # FR-218. A run can give evidence on more than one criterion or blocker.
    # Read only candidate notes for the already authorized runs in one query.
    def commit_summaries(ids)
      return {} if ids.empty? || !BuildCommands.enabled?

      notes = TaskRunEntry.where(task_run_id: ids, kind: "note", truncated: false)
        .where("text LIKE ?", "#{SUMMARY_PREFIX}%").order(:position).pluck(:task_run_id, :text)
      notes.each_with_object({}) do |(id, text), summaries|
        (summaries[id] ||= []) << text if text.length <= 8000 && valid_summary?(text)
      end
    end

    # A malformed note stays ordinary transcript text.
    def valid_summary?(text)
      data = JSON.parse(text.delete_prefix(SUMMARY_PREFIX))
      return false unless data.is_a?(Hash) && data["message"].is_a?(String)
      return false unless %w[added changed removed incomplete evidence].all? { |key| strings?(data[key]) }
      return false unless data["notices"].nil? || strings?(data["notices"])

      data["checks"].is_a?(Array) && data["checks"].all? do |check|
        check.is_a?(Hash) && check["command"].is_a?(String) &&
          (check["line"].nil? || check["line"].is_a?(String)) &&
          (check["exit_status"].nil? || check["exit_status"].is_a?(Integer))
      end
    rescue JSON::ParserError
      false
    end

    def strings?(values) = values.is_a?(Array) && values.all?(String)

    private_class_method :commit_summaries, :valid_summary?, :strings?

    def path(run, audience)
      prefix = audience == :owner ? "/v1/owner/tasks" : "/v1/tasks"
      "#{prefix}/#{run.task_id}/runs/#{run.id}/transcript"
    end

    # --- helpers ----------------------------------------------------------

    # Whether the run tables exist. Runs are an addition nothing else in the
    # engine depends on: at a schema before their migration, as the restore
    # drill runs today's code on (DEPLOY.md), no run is recorded or listed
    # and the loop goes on. Active Record caches the answer per process.
    def recording? = TaskRun.table_exists?

    def key_for(seat, lease_event_id)
      return "run:#{seat.run_started_at.utc.iso8601(6)}" if seat.credential_id && seat.run_started_at

      "lease:#{lease_event_id}"
    end

    # The seat's latest run of runs under key, or under a key it derived
    # for a later lease of the same run (ensure_run).
    def under_key(runs, seat, key)
      runs.where(seat_id: seat.id)
        .where("run_key = ? OR run_key LIKE ?", key, "#{TaskRun.sanitize_sql_like(key)}/%")
        .order(:position).last
    end

    def retried_start?(run, seat, credential_id)
      run.seat_id == seat.id && run.credential_id == credential_id && run.interruption.nil? &&
        run.provider_thread_id.nil? && !TaskRunEntry.where(task_run_id: run.id).exists?
    end

    # Every run of the event's task still open whose seat no longer holds
    # the task ends now. When the seat gave the task up itself (it
    # submitted, released or finished it: the event's actor), its runner
    # sent what it recorded first, so a transcript still recording with
    # entries is complete; when it lost the task otherwise (an expired
    # lease, a cancel, an edited contract), what the runner had not yet
    # sent is lost, and it is truncated (FR-203). A run with no entry
    # stays recording, which reads as unavailable, not_recorded.
    def lost(ctx, event)
      task = Task.find_by(id: event.task_id, workspace_id: event.workspace_id)
      return unless task

      open = TaskRun.where(workspace_id: task.workspace_id, task_id: task.id, ended_at: nil)
      open = open.where.not(seat_id: task.holder_seat_id) if task.holder_seat_id
      open.find_each do |run|
        changes = { ended_at: ctx.at, updated_at: ctx.at }
        if run.transcript_state == "recording" && TaskRunEntry.where(task_run_id: run.id).exists?
          own = event.actor_kind == "seat" && event.actor_id == run.seat_id
          changes[:transcript_state] = own ? "complete" : "truncated"
        end
        run.update!(changes)
      end
    end

    # A limit or a sign-out met by a seat's run on a task, and by no
    # review, job or mention: the seat's latest run on the task ends with
    # it, unless that run already ended for one.
    def interrupted(ctx, event)
      payload = event.payload || {}
      seat_id = value(payload, "seat_id")
      return unless event.task_id && seat_id && OTHER_WORK.all? { |key| value(payload, key).nil? }

      run = TaskRun.where(workspace_id: event.workspace_id, task_id: event.task_id, seat_id: seat_id).order(:position).last
      return unless run && run.interruption.nil?

      run.update!(interruption: INTERRUPTIONS.fetch(event.type), interruption_event_id: event.id,
        ended_at: run.ended_at || ctx.at, updated_at: ctx.at)
    end

    def entry_row(ctx, run, entry)
      recorded = entry.fetch("recorded_at")
      { workspace_id: run.workspace_id, task_run_id: run.id, position: entry.fetch("position"), kind: entry.fetch("kind"),
        text: entry.fetch("text"), truncated: entry.fetch("truncated"),
        recorded_at: recorded.is_a?(String) ? Time.iso8601(recorded) : recorded, created_at: ctx.at }
    end

    def entry_shape(entry)
      { "position" => entry.position, "kind" => entry.kind, "text" => entry.text, "truncated" => entry.truncated,
        "recorded_at" => time(entry.recorded_at) }
    end

    def value(payload, key) = payload[key] || payload[key.to_sym]

    def time(value) = value&.utc&.iso8601(6)

    private_class_method :key_for, :under_key, :retried_start?, :lost, :interrupted, :entry_row, :entry_shape, :value, :time
  end
end
