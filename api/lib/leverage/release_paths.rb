module Leverage
  # Where a hosted release finds its sealed identity and its permit. The
  # Linux release image seals hosted mode and the build UUID in /etc and
  # reads the permit the Mac app mounts read-only. The signed native Mac
  # runtime seals both inside its signed API copy and reads the permit from
  # the app's support folder, whose record path the runtime passes in
  # LEVERAGE_RELEASE_RECORD. Without it no permit is found, so a hosted
  # build refuses to start.
  module ReleasePaths
    DARWIN = RUBY_PLATFORM.include?("darwin")

    module_function

    def marker(name)
      DARWIN ? File.expand_path("../../config/native-release/#{name}", __dir__) : "/etc/#{name}"
    end

    def record
      return "/run/leverage-release/status.json" unless DARWIN

      ENV.fetch("LEVERAGE_RELEASE_RECORD", "")
    end
  end
end
