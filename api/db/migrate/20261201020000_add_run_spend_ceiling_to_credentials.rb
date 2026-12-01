# FR-077, ADR 0024 item 17: an API token's per-run spend ceiling, in US
# dollars, set at Add credential and changed by set_spend_ceiling. A login
# has none. Earlier tokens keep none until the owner sets one; a token
# with no ceiling is no candidate.
class AddRunSpendCeilingToCredentials < ActiveRecord::Migration[8.1]
  def change
    add_column :credentials, :run_spend_ceiling, :decimal, precision: 14, scale: 6
    add_check_constraint :credentials, "run_spend_ceiling IS NULL OR (kind = 'api_token' AND run_spend_ceiling > 0)",
      name: "credentials_run_spend_ceiling_is_a_tokens"
  end
end
