require "test_helper"
require_relative "accounts_support"

# set_spend_ceiling (FR-077, ADR 0024 item 17): the owner changes an added
# API token's per-run spend ceiling, which writes credential.ceiling_changed
# with the new ceiling. A login has no ceiling.
class SetSpendCeilingTest < ActiveSupport::TestCase
  include AccountsSupport

  setup { use_scenario }

  def set_ceiling(credential, value, **options)
    owner_command("set_spend_ceiling", { "id" => credential.id, "run_spend_ceiling" => value }, **options)
  end

  test "changes a token's ceiling and writes credential.ceiling_changed as the owner, with the key" do
    token = scenario.token_credential(provider: "openrouter", run_spend_ceiling: "2.00")
    key = new_key

    written = events_written { assert_completed(set_ceiling(token, "7.25", key: key)) }

    event = written.sole
    assert_equal [ "credential.ceiling_changed", 1, "credential", token.id, "owner", scenario.owner.id, key,
                   { "run_spend_ceiling" => 7.25 } ],
      [ event.type, event.schema_version, event.subject_kind, event.subject_id, event.actor_kind, event.actor_id,
        event.command_id, event.payload ]
    assert_equal BigDecimal("7.25"), token.reload.run_spend_ceiling
  end

  test "the owner's credential list shows a token's model and ceiling as a decimal string, and null for a login" do
    token = scenario.token_credential(provider: "openrouter", model: "anthropic/claude-sonnet-5.5", run_spend_ceiling: "2.00")
    login = scenario.credential
    assert_completed(set_ceiling(token, "7.25"))

    rows = Leverage::Reads::Credentials.call(scenario.workspace_id).fetch(:credentials).to_h do |row|
      [ row.fetch(:credential).fetch(:id), row.fetch(:credential) ]
    end
    assert_equal [ "anthropic/claude-sonnet-5.5", "7.25" ], rows.fetch(token.id).values_at(:model, :run_spend_ceiling)
    assert_nil rows.fetch(login.id).fetch(:run_spend_ceiling)
  end

  test "sets a ceiling on a token added without one" do
    token = scenario.token_credential(provider: "openrouter")

    assert_equal [ "credential.ceiling_changed" ], events_written { assert_completed(set_ceiling(token, "2")) }.map(&:type)
    assert_equal BigDecimal("2"), token.reload.run_spend_ceiling
  end

  test "an unchanged ceiling completes with no event" do
    token = scenario.token_credential(provider: "openrouter", run_spend_ceiling: "2.00")

    assert_empty events_written { assert_completed(set_ceiling(token, "2.000000")) }
  end

  test "a login, a missing ceiling, zero, a negative or a malformed one is invalid and changes nothing" do
    token = scenario.token_credential(provider: "openrouter", run_spend_ceiling: "2.00")
    login = scenario.credential

    assert_raises(T::Invalid) { set_ceiling(login, "2.00") }
    [ nil, "0", "-1", "1e3", "2.1234567", 3 ].each do |value|
      assert_raises(T::Invalid, value.inspect) { set_ceiling(token, value) }
    end
    assert_equal BigDecimal("2"), token.reload.run_spend_ceiling
    assert_nil login.reload.run_spend_ceiling
  end

  test "does not find an unknown credential, an add still running or another workspace's token" do
    [ Credential.new(id: SecureRandom.uuid), scenario.token_credential(provider: "openrouter", added: false),
      Scenario.new.token_credential(provider: "openrouter") ].each do |credential|
      assert_raises(T::NotFound) { set_ceiling(credential, "3.00") }
    end
  end
end
