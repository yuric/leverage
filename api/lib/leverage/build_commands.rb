module Leverage
  # FR-216. The runner checks the same contract before granting a command.
  module BuildCommands
    SWITCH = "LEVERAGE_BUILD_COMMANDS_ENABLED".freeze
    RULES = Contract.load("build_commands.json")
    ENTRY = Regexp.new(RULES.fetch("entry_pattern"))
    VERSION_SUFFIX = Regexp.new(RULES.fetch("version_suffix_pattern"))

    module_function

    def enabled? = ENV[SWITCH] == "true" && Project.column_names.include?("build_commands")

    def valid?(commands)
      commands.is_a?(Array) && commands.size <= RULES.fetch("max_entries") && commands.all? { |entry| allowed?(entry) }
    end

    def allowed?(entry)
      return false unless entry.is_a?(String) && entry.size <= RULES.fetch("max_length") && ENTRY.match?(entry)

      program, subcommand = entry.split(" ", 3)
      name = program.downcase.sub(VERSION_SUFFIX, "")
      return false if RULES.fetch("refused_programs").include?(name)

      allowed = RULES.fetch("allowed_subcommands")[name]
      !allowed || allowed.include?(subcommand)
    end
    private_class_method :allowed?
  end
end
