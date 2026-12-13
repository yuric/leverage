require_relative "contract_helper"

# FR-216. The same file drives the API and the generated runner checks.
class BuildCommandsContractTest < Minitest::Test
  include ContractTestHelpers

  def test_the_rules_have_their_shape_and_refuse_each_program
    rules = Leverage::Contract.load("build_commands.json")
    assert_empty meta_errors("build_commands", rules)
    assert_equal [ 20, 200 ], rules.values_at("max_entries", "max_length")
    rules.fetch("refused_programs").each do |program|
      refute Leverage::BuildCommands.valid?([ program ]), program
      refute Leverage::BuildCommands.valid?([ "#{program.upcase} test" ]), program
    end
    rules.fetch("allowed_subcommands").each do |program, subcommands|
      refute Leverage::BuildCommands.valid?([ program ]), program
      subcommands.each { |word| assert Leverage::BuildCommands.valid?([ "#{program} #{word}" ]) }
    end
    assert Leverage::BuildCommands.valid?([])
    [ nil, 1, {}, "make" ].each { |list| refute Leverage::BuildCommands.valid?(list) }
    [ nil, 1, {}, [] ].each { |entry| refute Leverage::BuildCommands.valid?([ entry ]) }
  end
end
