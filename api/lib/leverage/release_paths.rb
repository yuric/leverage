require "etc"

module Leverage
  # Where a hosted release finds its sealed identity and its permit. The
  # Linux release image seals hosted mode and the build UUID in /etc and
  # reads the permit the Mac app mounts read-only. The signed native Mac
  # candidate seals both inside its signed API copy and reads the permit
  # from the candidate's support folder, which the Mac app owns.
  module ReleasePaths
    DARWIN = RUBY_PLATFORM.include?("darwin")
    NATIVE_SUPPORT = "Library/Application Support/Leverage Native Candidate".freeze

    module_function

    def marker(name)
      DARWIN ? File.expand_path("../../config/native-release/#{name}", __dir__) : "/etc/#{name}"
    end

    def record
      return "/run/leverage-release/status.json" unless DARWIN

      File.join(Etc.getpwuid.dir, NATIVE_SUPPORT, "server/release-status/status.json")
    end
  end
end
