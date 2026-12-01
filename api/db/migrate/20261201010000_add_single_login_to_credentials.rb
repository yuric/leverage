# FR-064: whether a provider allows one login per workspace is its provider
# descriptor's single_login. Add credential copies it onto the row, and one
# partial unique index on that column replaces the Gemini-only index, so a
# new single-login provider needs no migration.
#
# A workspace that already holds two logins of a single-login provider
# stops the migration with a list of them; nothing is deleted.
class AddSingleLoginToCredentials < ActiveRecord::Migration[8.1]
  class DuplicateLogins < StandardError; end

  INDEX = "index_credentials_one_single_login_per_workspace".freeze

  def up
    providers = single_login_providers
    refuse_duplicates(providers)

    add_column :credentials, :single_login, :boolean
    connection.exec_update(<<~SQL.squish, "Set single_login from the provider descriptors", [ providers.to_json ])
      UPDATE credentials SET single_login = provider IN (SELECT jsonb_array_elements_text($1::jsonb))
    SQL
    change_column_null :credentials, :single_login, false

    remove_index :credentials, name: "index_credentials_one_gemini_login_per_workspace"
    add_index :credentials, [ :workspace_id, :provider ], unique: true, where: "single_login AND kind = 'login'",
      name: INDEX
  end

  def down
    remove_index :credentials, name: INDEX
    remove_column :credentials, :single_login
    add_index :credentials, :workspace_id, unique: true, where: "provider = 'gemini' AND kind = 'login'",
      name: "index_credentials_one_gemini_login_per_workspace"
  end

  private

  # The providers whose descriptor in api/contract/providers/ says
  # single_login, read when the migration runs.
  def single_login_providers
    Leverage::Contract.root.join("providers").glob("*.json").sort
      .map { |path| JSON.parse(path.read) }
      .select { |descriptor| descriptor.fetch("single_login") }
      .map { |descriptor| descriptor.fetch("provider") }
  end

  def refuse_duplicates(providers)
    rows = connection.exec_query(<<~SQL.squish, "Find duplicate single-login logins", [ providers.to_json ]).to_a
      SELECT workspace_id, provider, count(*) AS logins,
        string_agg(id::text || ' (handoff position ' || position || ')', ', ' ORDER BY position) AS listed
      FROM credentials
      WHERE kind = 'login' AND provider IN (SELECT jsonb_array_elements_text($1::jsonb))
      GROUP BY workspace_id, provider
      HAVING count(*) > 1
      ORDER BY workspace_id, provider
    SQL
    return if rows.empty?

    found = rows.map do |row|
      "workspace #{row.fetch("workspace_id")} holds #{row.fetch("logins")} #{row.fetch("provider")} logins: " \
        "#{row.fetch("listed")}"
    end
    raise DuplicateLogins, <<~MESSAGE.squish
      A workspace may hold one login of each single-login provider, and #{found.join("; ")}.
      Nothing was changed. With the earlier version of Leverage, remove all but one of each of them in Credentials,
      then start this version again.
    MESSAGE
  end
end
