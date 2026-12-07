require "test_helper"

# FR-219, ADR 0046 item 5: the switch is on only for the exact value "true".
class SubagentsTest < ActiveSupport::TestCase
  KEY = "LEVERAGE_SUBAGENTS_ENABLED".freeze

  setup { @before = ENV.fetch(KEY, nil) }

  teardown { @before ? ENV[KEY] = @before : ENV.delete(KEY) }

  test "is off when unset" do
    ENV.delete(KEY)

    assert_not Leverage::Subagents.enabled?
  end

  test "is on only for the exact value true" do
    ENV[KEY] = "true"

    assert Leverage::Subagents.enabled?
    [ "TRUE", "True", "1", "false", " true", "true ", "yes", "" ].each do |value|
      ENV[KEY] = value

      assert_not Leverage::Subagents.enabled?, value.inspect
    end
  end
end
