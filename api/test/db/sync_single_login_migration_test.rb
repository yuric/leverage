require "test_helper"
require "fileutils"
require "tmpdir"
require_relative "rows"
require_relative "../../db/migrate/20261210160000_sync_single_login_from_provider_descriptors"

# FR-064: when existing providers switch single_login from true to false (as
# Gemini and Grok did once each gained an isolated settings folder), this
# migration syncs existing credential rows to match the current descriptors for
# data hygiene, while refusing duplicates if any descriptor sets
# single_login: true.
class SyncSingleLoginMigrationTest < ActiveSupport::TestCase
  include DbRows

  teardown do
    Leverage::Contract.root = nil
    FileUtils.remove_entry(@contract) if @contract
  end

  test "it clears stale single_login flags on existing Gemini and Grok rows to match current descriptors" do
    grok = credential(provider: "grok", single_login: true)
    gemini = credential(provider: "gemini", single_login: true)
    codex = credential(provider: "codex", single_login: false)
    token = credential(provider: "grok_api", kind: "api_token", single_login: false)

    migrate

    flags = sql("SELECT id, single_login FROM credentials").rows.to_h
    assert_equal false, flags.fetch(grok)
    assert_equal false, flags.fetch(gemini)
    assert_equal false, flags.fetch(codex)
    assert_equal false, flags.fetch(token)
  end

  test "down raises IrreversibleMigration because prior descriptor flags are not stored" do
    assert_raises(ActiveRecord::IrreversibleMigration) do
      ActiveRecord::Migration.suppress_messages { SyncSingleLoginFromProviderDescriptors.new.migrate(:down) }
    end
  end

  test "it sets single_login true when a descriptor enables it and refuses duplicates without changing rows" do
    with_single_login_providers("grok") do
      first = credential(provider: "grok", single_login: false)
      second = credential(provider: "grok", single_login: false)
      other_workspace = insert("workspaces", {})
      credential(provider: "grok", workspace_id: other_workspace, single_login: false)

      error = assert_raises(SyncSingleLoginFromProviderDescriptors::DuplicateLogins) { migrate }

      assert_includes error.message, "workspace #{workspace}"
      assert_includes error.message, "2 grok logins"
      assert_includes error.message, first
      assert_includes error.message, second
      assert_not_includes error.message, other_workspace
      flags = sql("SELECT id, single_login FROM credentials").rows.to_h
      assert_equal [ false, false ], [ flags.fetch(first), flags.fetch(second) ]

      sql("DELETE FROM credentials WHERE id = $1", second)
      migrate

      assert_equal true, sql("SELECT single_login FROM credentials WHERE id = $1", first).rows.first.first
      assert_rejected(ActiveRecord::RecordNotUnique) { credential(provider: "grok") }
    end
  end

  private

  def with_single_login_providers(*providers)
    @contract = Dir.mktmpdir("contract")
    FileUtils.cp_r("#{Rails.root.join("contract")}/.", @contract)
    providers.each do |provider|
      path = Pathname.new(@contract).join("providers/#{provider}.json")
      data = JSON.parse(path.read)
      data["single_login"] = true
      path.write(JSON.pretty_generate(data))
    end
    Leverage::Contract.root = @contract
    yield
  ensure
    Leverage::Contract.root = nil
  end

  def migrate
    ActiveRecord::Migration.suppress_messages { SyncSingleLoginFromProviderDescriptors.new.migrate(:up) }
  end
end
