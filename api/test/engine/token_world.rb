require "fileutils"
require "tmpdir"

# Copies of the contract for the server's token checks (FR-071, ADR 0024
# item 21). In tokens_run_work, OpenRouter's descriptor says runs_work, and
# a made-up command-line harness "madeup_chat", the only one that accepts
# its wire family, openai_chat, has the capabilities a test gives it.
# Nothing there names a real harness, so the server's checks are proven
# from the files alone (FR-084). In tokens_switched_off, every token
# provider says it carries out no work, as each did before its switch-on
# pull request.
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

  def tokens_switched_off
    root = copy_contract
    root.glob("providers/*.json").each do |file|
      descriptor = JSON.parse(file.read)
      next unless descriptor["api"]

      file.write(JSON.pretty_generate(descriptor.merge("runs_work" => false)))
    end
    Leverage::Contract.root = @token_world
  end

  def tokens_run_work(can_act: true, can_run_commands: true, can_review: true)
    root = copy_contract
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

  def copy_contract
    @token_world = Dir.mktmpdir("contract")
    REAL_CONTRACT.children.reject { |child| child.basename.to_s == "traces" }
      .each { |child| FileUtils.cp_r(child, @token_world) }
    Pathname.new(@token_world)
  end

  # An added OpenRouter token with a model and a per-run spend ceiling, so
  # it can be a candidate.
  def working_token(scenario, model: MODEL, run_spend_ceiling: "2.00", **columns)
    scenario.token_credential(provider: PROVIDER, model: model, run_spend_ceiling: run_spend_ceiling, **columns)
  end
end
