require "test_helper"
require "fileutils"
require "tmpdir"
require_relative "rows"
require_relative "../../db/migrate/20261201010000_add_single_login_to_credentials"

# FR-064: the migration that adds credentials.single_login stops on a
# workspace that already holds two logins of a single-login provider,
# naming them, and otherwise sets the column from the provider descriptors
# and adds the one partial unique index. Tested with a copy of the contract
# where grok and gemini declare single_login: true, as when the migration ran.
class SingleLoginMigrationTest < ActiveSupport::TestCase
  include DbRows

  setup do
    earlier_schema
    @contract = Dir.mktmpdir("contract")
    FileUtils.cp_r("#{Rails.root.join("contract")}/.", @contract)
    %w[grok gemini].each do |provider|
      path = Pathname.new(@contract).join("providers/#{provider}.json")
      data = JSON.parse(path.read)
      data["single_login"] = true
      path.write(JSON.pretty_generate(data))
    end
    Leverage::Contract.root = @contract
  end

  teardown do
    Leverage::Contract.root = nil
    FileUtils.remove_entry(@contract) if @contract
  end

  test "it sets single_login from each provider's descriptor and adds the index" do
    grok = old_credential(provider: "grok")
    gemini = old_credential(provider: "gemini")
    codex = [ old_credential(provider: "codex"), old_credential(provider: "codex") ]
    tokens = [ old_credential(provider: "grok_api", kind: "api_token"),
               old_credential(provider: "grok_api", kind: "api_token") ]

    migrate

    flags = sql("SELECT id, single_login FROM credentials").rows.to_h
    assert_equal true, flags.fetch(grok)
    assert_equal true, flags.fetch(gemini)
    assert_equal [ false, false ], codex.map { |id| flags.fetch(id) }
    assert_equal [ false, false ], tokens.map { |id| flags.fetch(id) }

    nullable = sql("SELECT is_nullable FROM information_schema.columns " \
                   "WHERE table_name = 'credentials' AND column_name = 'single_login'").rows.first.first
    assert_equal "NO", nullable
    assert_rejected(ActiveRecord::RecordNotUnique) { credential(provider: "grok") }
    assert_rejected(ActiveRecord::RecordNotUnique) { credential(provider: "gemini") }
    assert_accepted { credential(provider: "codex") }
  end

  test "it stops on a workspace with two logins of a single-login provider and names them" do
    first = old_credential(provider: "grok")
    second = old_credential(provider: "grok")
    other_workspace = insert("workspaces", {})
    old_credential(provider: "grok", workspace_id: other_workspace)
    old_credential(provider: "grok_api", kind: "api_token")
    old_credential(provider: "grok_api", kind: "api_token")

    error = assert_raises(AddSingleLoginToCredentials::DuplicateLogins) { migrate }

    assert_includes error.message, "workspace #{workspace}"
    assert_includes error.message, "2 grok logins"
    assert_includes error.message, first
    assert_includes error.message, second
    assert_not_includes error.message, other_workspace
    assert_not_includes error.message, "grok_api"
    assert_empty sql("SELECT 1 FROM information_schema.columns " \
                     "WHERE table_name = 'credentials' AND column_name = 'single_login'").rows
    assert_equal 2, sql("SELECT count(*) FROM credentials WHERE workspace_id = $1 AND provider = 'grok'",
      workspace).rows.first.first
  end

  private

  # The credentials table as it was before the migration, inside this
  # test's transaction.
  def earlier_schema
    db.execute(<<~SQL)
      DROP INDEX index_credentials_one_single_login_per_workspace;
      ALTER TABLE credentials DROP COLUMN single_login;
      CREATE UNIQUE INDEX index_credentials_one_gemini_login_per_workspace ON credentials (workspace_id)
        WHERE provider = 'gemini' AND kind = 'login';
    SQL
  end

  def old_credential(provider:, kind: "login", workspace_id: workspace)
    @old_positions = (@old_positions || 100) + 1
    insert("credentials", workspace_id: workspace_id, kind: kind, provider: provider,
      name: "account #{@old_positions}", position: @old_positions)
  end

  def migrate
    ActiveRecord::Migration.suppress_messages { AddSingleLoginToCredentials.new.migrate(:up) }
  end
end
