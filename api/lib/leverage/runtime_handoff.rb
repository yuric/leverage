require "digest"
require "json"
require "tempfile"

module Leverage
  # A verified restore stays closed at PostgreSQL itself. Its source can
  # cancel until it durably names this exact cluster, database and build.
  class RuntimeHandoff
    # This version's migrations, oldest first. A source checks, before it
    # stops, that its own are these or the earliest of them: staging runs
    # the rest (Backup.migrate!).
    def self.migrations = ActiveRecord::Base.connection_pool.migration_context.migrations.map(&:version).sort.map(&:to_s)

    def self.schema(versions = migrations) = Digest::SHA256.hexdigest(versions.join("\n") + "\n")

    def self.profile(target)
      system = Backup.with_pg(target, Backup::MAINTENANCE_DATABASE) do |pg|
        pg.exec("SELECT system_identifier FROM pg_control_system()").getvalue(0, 0)
      end
      versions = migrations
      { "version" => 1, "schema" => schema(versions), "migrations" => versions, "system_identifier" => system,
        "database" => target.database, "build" => ReleasePermit::BUILD || "development" }
    end

    attr_reader :watermarks

    def initialize(checkpoint, target, phase:)
      @source = JSON.parse(File.read(checkpoint))
      @target = target
      unless @source.is_a?(Hash) && @source["version"] == 1 && @source["phase"] == phase &&
          @source["generation"].to_s.match?(/\A[0-9a-f]{64}\z/) && @source["sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
        raise Backup::Refused, "The source fence has no matching #{phase} checkpoint."
      end
      @profile = self.class.profile(target)
      raise Backup::Refused, "The destination's migrations changed after its profile." unless @source.dig("target", "schema") == @profile["schema"]
      raise Backup::Refused, "The source selected another destination." unless @source["target"] == @profile

      @watermarks = @source["workspaces"]
      raise Backup::Refused, "Missing source workspace watermarks." unless @watermarks.is_a?(Array) && @watermarks.any?
    rescue SystemCallError, JSON::ParserError
      raise Backup::Refused, "The source checkpoint could not be read."
    end

    def verify_archive!(file)
      raise Backup::Refused, "The source archive digest differs from its checkpoint." unless Digest::SHA256.file(file).hexdigest == @source["sha256"]
    end

    def hold!(staging)
      Backup.with_pg(@target, Backup::MAINTENANCE_DATABASE) do |pg|
        receipt = identity.merge("stage_id" => SecureRandom.hex(32))
        name = pg.quote_ident(staging.database)
        pg.transaction do
          pg.exec("COMMENT ON DATABASE #{name} IS #{pg.escape_literal(JSON.generate(receipt))}")
          pg.exec("ALTER DATABASE #{name} ALLOW_CONNECTIONS false")
        end
      end
    end

    def write_receipt!(path)
      receipt = Backup.with_pg(@target, Backup::MAINTENANCE_DATABASE) do |pg|
        record, held = marker(pg)
        raise Backup::Refused, "The destination is already enabled." unless held
        record
      end
      # Link publishes without replacing another destination's receipt. If
      # publication was interrupted, the held database reproduces the same one.
      Tempfile.create([ "runtime-stage-", ".json" ], File.dirname(path)) do |file|
        file.write(JSON.generate(receipt) + "\n")
        file.flush
        file.fsync
        begin
          File.link(file.path, path)
        rescue Errno::EEXIST
          raise Backup::Refused, "Another staging receipt exists." unless JSON.parse(File.read(path)) == receipt
        end
        File.open(File.dirname(path)) { |dir| dir.fsync }
      end
    rescue SystemCallError, JSON::ParserError
      raise Backup::Refused, "Could not publish the target receipt. Keep the target held and retry staging."
    end

    def enable!
      Backup.with_pg(@target, Backup::MAINTENANCE_DATABASE) do |pg|
        record, held = marker(pg)
        raise Backup::Refused, "The source handed off to another destination." unless record == @source["destination"]
        pg.exec("ALTER DATABASE #{pg.quote_ident(@target.database)} ALLOW_CONNECTIONS true") if held
      end
    end

    private

    def identity
      @profile.merge("generation" => @source["generation"], "sha256" => @source["sha256"])
    end

    def marker(pg)
      row = pg.exec_params(<<~SQL, [ @target.database ]).first
        SELECT datallowconn, shobj_description(oid, 'pg_database') AS marker
        FROM pg_database WHERE datname = $1
      SQL
      record = JSON.parse(row.fetch("marker")) if row && row["marker"]
      unless record.is_a?(Hash) && record.except("stage_id") == identity && record["stage_id"].to_s.match?(/\A[0-9a-f]{64}\z/)
        raise Backup::Refused, "The destination is not this verified staged database."
      end
      [ record, row["datallowconn"] == "f" ]
    rescue JSON::ParserError
      raise Backup::Refused, "The destination has no matching staging receipt."
    end
  end
end
