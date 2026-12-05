module Leverage
  # Only packaged releases have a build UUID. The signed Mac app atomically
  # replaces the record in a host directory mounted read-only in API and sweep.
  module ReleasePermit
    # Packaged images always carry a fixed, valid UUID. A missing build
    # marker in such an image must fail during boot, before db:prepare.
    BUILD = HostedAccount.image_mode == "hosted" ? File.read(ReleasePaths.marker("leverage-release-build")).strip : nil
    RECORD = ReleasePaths.record
    WEEK = 7 * 24 * 3600

    class Denied < StandardError; end

    module_function

    def allowed?(build: BUILD, path: RECORD, now: Time.current.to_f)
      return true if build.nil?
      return false unless /\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z/.match?(build)

      record = JSON.parse(File.read(path, 2 * 1024 * 1024))
      return false unless record.is_a?(Hash) && record["build_id"] == build && record["usable_offline"] == true

      start, deadline = record.values_at("verified_at", "permit_until")
      start.is_a?(Numeric) && deadline.is_a?(Numeric) && start <= now && now < deadline && deadline <= start + WEEK
    rescue IOError, SystemCallError, JSON::ParserError
      false
    end

    def check!
      raise Denied, "Check this build's release status in Leverage" unless allowed?
    end
  end
end
