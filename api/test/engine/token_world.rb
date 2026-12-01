require "fileutils"
require "tmpdir"

# A copy of the contract in which an API token carries out work, as it will
# once a token provider's descriptor is switched on (FR-071, ADR 0024 item
# 21): OpenRouter's descriptor says runs_work, and a made-up command-line
# harness "madeup_chat" accepts its wire family, openai_chat, with the
# capabilities a test gives it. Nothing here names a real harness, so the
# server's checks are proven from the files alone (FR-084).
#
#   include TokenWorld
#   setup { tokens_run_work(can_act: false) }
#
# The copy is read in place of the real contract until teardown.
module TokenWorld
  REAL_CONTRACT = Rails.root.join("contract")
  PROVIDER = "openrouter".freeze
  HARNESS = "madeup_chat".freeze
  # A model of OpenRouter's catalog snapshot that has a price and takes tools.
  MODEL = "anthropic/claude-sonnet-5.5".freeze

  def self.included(base)
    base.teardown do
      Leverage::Contract.root = nil
      FileUtils.remove_entry(@token_world) if @token_world
    end
  end

  def tokens_run_work(can_act: true, can_run_commands: true, can_review: true)
    @token_world = Dir.mktmpdir("contract")
    REAL_CONTRACT.children.reject { |child| child.basename.to_s == "traces" }
      .each { |child| FileUtils.cp_r(child, @token_world) }
    root = Pathname.new(@token_world)
    descriptor = root.join("providers/#{PROVIDER}.json")
    descriptor.write(JSON.pretty_generate(JSON.parse(descriptor.read).merge("runs_work" => true)))
    # The made-up harness is the only one that accepts openai_chat, so the
    # token's harness is never ambiguous (ADR 0024 item 5) and the test's
    # capabilities are the ones the server reads.
    root.glob("harnesses/*.json").each do |file|
      accepted = JSON.parse(file.read).dig("accepts", "api_token_wire_families") || []
      file.delete if accepted.include?("openai_chat")
    end
    root.join("harnesses/#{HARNESS}.json").write(JSON.generate("schema_version" => 1, "harness" => HARNESS,
      "display_name" => "Made-up Chat", "runtime" => "cli_tool",
      "accepts" => { "logins" => [], "api_token_wire_families" => [ "openai_chat" ] },
      "can_review" => can_review, "can_act" => can_act, "can_run_commands" => can_run_commands, "sources" => {}))
    Leverage::Contract.root = @token_world
  end

  # An added OpenRouter token with a model and a per-run spend ceiling, so
  # it can be a candidate.
  def working_token(scenario, model: MODEL, run_spend_ceiling: "2.00", **columns)
    scenario.token_credential(provider: PROVIDER, model: model, run_spend_ceiling: run_spend_ceiling, **columns)
  end
end
