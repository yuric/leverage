class MacInteraction < ApplicationRecord
  belongs_to :user

  RETENTION = 14.days
  MAX_TRACE_EVENTS = 10_000
  class TraceTooLarge < StandardError; end

  def self.store(user_id, rows)
    # Use a filtered bind so neither the values nor the raw request reach SQL logs.
    binds = [
      ActiveRecord::Relation::QueryAttribute.new("user_id", user_id, ActiveRecord::Type::String.new),
      ActiveRecord::Relation::QueryAttribute.new("received_at", Time.current, ActiveRecord::Type::DateTime.new),
      ActiveRecord::Relation::QueryAttribute.new("mac_interaction_events", rows, ActiveRecord::Type::Json.new)
    ]
    connection_pool.with_connection do |db|
      db.exec_insert(<<~SQL, "Store Mac interactions", binds)
        INSERT INTO mac_interactions (
          user_id, received_at, schema_version, app, build, recording,
          sequence, elapsed_ms, section, kind, control, key_window_ms, active_ms, details
        )
        SELECT $1::uuid, $2::timestamp, schema_version, app, build, recording,
          sequence, elapsed_ms, section, kind, control, key_window_ms, active_ms, details
        FROM jsonb_to_recordset($3::jsonb) AS events (
          schema_version integer, app text, build text, recording uuid,
          sequence bigint, elapsed_ms bigint, section text, kind text, control text,
          key_window_ms bigint, active_ms bigint, details jsonb
        )
        ON CONFLICT (user_id, recording, sequence) DO NOTHING
      SQL
    end
  end

  def self.prune
    where(received_at: ..RETENTION.ago).delete_all
  end

  def self.summary
    retained
      .group(:section, :kind, :control).order(:section, :kind, :control)
      .pluck(:section, :kind, :control, Arel.sql("COUNT(*)"), Arel.sql("SUM(COALESCE(active_ms, key_window_ms, 0))"))
      .map do |section, kind, control, count, active_ms|
        { section: section, kind: kind, control: control, events: count, active_ms: active_ms.to_i }
      end
  end

  def self.trace(recording)
    unless recording.is_a?(String) && MacInteractionBatch::UUID.match?(recording)
      raise ArgumentError, "Supply one recording UUID."
    end

    recording_events = retained.where(recording: recording)
    single_owner = recording_events.select(:recording).group(:recording).having("COUNT(DISTINCT user_id) = 1")
    events = recording_events.where(recording: single_owner).order(:sequence).limit(MAX_TRACE_EVENTS + 1).to_a
    raise TraceTooLarge, "The recording exceeds the #{MAX_TRACE_EVENTS}-event export limit." if events.size > MAX_TRACE_EVENTS

    events.map do |event|
      event.details.merge(
        "schema" => event.schema_version, "app" => event.app, "build" => event.build, "recording" => event.recording,
        "sequence" => event.sequence, "elapsedMS" => event.elapsed_ms, "section" => event.section, "kind" => event.kind,
        "control" => event.control, "keyWindowMS" => event.key_window_ms, "activeMS" => event.active_ms
      ).compact
    end
  end

  def self.retained
    where("received_at > ?", RETENTION.ago)
  end
  private_class_method :retained
end
