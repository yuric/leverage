class AddHostedApps < ActiveRecord::Migration[8.1]
  def change
    # The hosted account ID the hosting service names accounts by: a
    # numeric ID, written as a decimal string (hosting-api.md, Conventions).
    # PostgreSQL numbers existing accounts when the column is added.
    add_column :users, :numeric_id, :bigserial, null: false
    add_index :users, :numeric_id, unique: true
    # The version of the last Lock or Unlock sent to the hosting service.
    add_column :users, :hosting_state_version, :bigint, null: false, default: 0

    # Lock, Unlock and teardown requests for the hosting service's admin API
    # (FR-184, FR-185). No foreign key: a teardown outlives its account.
    create_table :hosting_requests do |t|
      t.bigint :account_id, null: false
      t.string :kind, null: false
      t.string :state
      t.bigint :version
      t.datetime :available_at, null: false, index: true
      t.integer :attempts, null: false, default: 0
      t.index %i[account_id kind], unique: true
      t.check_constraint "(kind = 'state' AND state IN ('active', 'disabled') AND version > 0) OR " \
        "(kind = 'teardown' AND state IS NULL AND version IS NULL)", name: "valid_hosting_request"
    end

    # One-time gate codes (FR-182, HA-14). Only the digest is kept.
    create_table :gate_codes do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.string :token_digest, limit: 64, null: false, index: { unique: true }
      t.string :host, limit: 253, null: false
      t.string :role, null: false
      t.datetime :expires_at, null: false, index: true
      t.check_constraint "role IN ('owner', 'admin')", name: "valid_gate_code_role"
    end

    # Signatures of identity headers already accepted, kept for their
    # freshness window so a captured header cannot be replayed.
    create_table :hosting_call_nonces, id: { type: :string, limit: 64 } do |t|
      t.datetime :expires_at, null: false, index: true
    end
  end
end
