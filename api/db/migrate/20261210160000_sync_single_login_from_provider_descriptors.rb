# FR-064: sync credentials.single_login from the current provider descriptors.
# Gemini and Grok now isolate each account in its own settings folder
# (`single_login: false`). Because the partial unique index covers only rows
# where `single_login AND kind = 'login'`, newly inserted rows already follow
# the descriptor; this migration brings existing rows into step with their
# descriptors for data hygiene (and refuses duplicates if a descriptor sets
# `single_login: true`).
#
# If any provider descriptor sets single_login: true and a workspace already
# holds two logins of that provider, stop with a list of them; nothing is
# changed.
class SyncSingleLoginFromProviderDescriptors < ActiveRecord::Migration[8.1]
  class DuplicateLogins < StandardError; end

  def up
    providers = single_login_providers
    refuse_duplicates(providers)

    connection.exec_update(<<~SQL.squish, "Sync single_login from the provider descriptors", [ providers.to_json ])
      UPDATE credentials
      SET single_login = (kind = 'login' AND provider IN (SELECT jsonb_array_elements_text($1::jsonb)))
      WHERE single_login IS DISTINCT FROM (kind = 'login' AND provider IN (SELECT jsonb_array_elements_text($1::jsonb)))
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration,
      "Cannot restore prior credentials.single_login flags without the previous release's provider descriptors."
  end

  private

  def single_login_providers
    Leverage::Contract.root.join("providers").glob("*.json").sort
      .map { |path| JSON.parse(path.read) }
      .select { |descriptor| descriptor.fetch("single_login") }
      .map { |descriptor| descriptor.fetch("provider") }
  end

  def refuse_duplicates(providers)
    return if providers.empty?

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
