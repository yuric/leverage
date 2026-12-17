# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_16_230000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "account_deletion_notices", force: :cascade do |t|
    t.string "email_address", limit: 254, null: false
    t.datetime "available_at", null: false
    t.integer "attempts", default: 0, null: false
    t.boolean "by_admin", default: false, null: false
    t.index ["available_at"], name: "index_account_deletion_notices_on_available_at"
  end

  create_table "account_mail_requests", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.string "purpose", null: false
    t.datetime "available_at", null: false
    t.integer "attempts", default: 0, null: false
    t.index ["available_at"], name: "index_account_mail_requests_on_available_at"
    t.index ["user_id", "purpose"], name: "index_account_mail_requests_on_user_id_and_purpose", unique: true
    t.index ["user_id"], name: "index_account_mail_requests_on_user_id"
    t.check_constraint "purpose::text = ANY (ARRAY['verify'::character varying, 'recover'::character varying]::text[])", name: "valid_mail_purpose"
  end

  create_table "active_storage_attachments", force: :cascade do |t|
    t.string "name", null: false
    t.string "record_type", null: false
    t.uuid "record_id", null: false
    t.bigint "blob_id", null: false
    t.datetime "created_at", null: false
    t.index ["blob_id"], name: "index_active_storage_attachments_on_blob_id"
    t.index ["record_type", "record_id", "name", "blob_id"], name: "index_active_storage_attachments_uniqueness", unique: true
  end

  create_table "active_storage_blobs", force: :cascade do |t|
    t.string "key", null: false
    t.string "filename", null: false
    t.string "content_type"
    t.text "metadata"
    t.string "service_name", null: false
    t.bigint "byte_size", null: false
    t.string "checksum"
    t.datetime "created_at", null: false
    t.index ["key"], name: "index_active_storage_blobs_on_key", unique: true
  end

  create_table "active_storage_variant_records", force: :cascade do |t|
    t.bigint "blob_id", null: false
    t.string "variation_digest", null: false
    t.index ["blob_id", "variation_digest"], name: "index_active_storage_variant_records_uniqueness", unique: true
  end

  create_table "admin_changes", force: :cascade do |t|
    t.uuid "actor_id", null: false
    t.uuid "target_id"
    t.string "field", null: false
    t.datetime "created_at", null: false
  end

  create_table "billing_activities", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "subscription_id", null: false
    t.string "source", null: false
    t.string "kind", null: false
    t.string "actor", null: false
    t.uuid "actor_id"
    t.string "event_id"
    t.string "previous_plan"
    t.string "plan"
    t.string "provider_status"
    t.bigint "amount_cents"
    t.string "currency", limit: 3
    t.datetime "occurred_at", null: false
    t.index ["user_id", "livemode", "occurred_at", "id"], name: "billing_activity_timeline"
    t.index ["user_id", "livemode", "subscription_id", "source", "kind"], name: "billing_activity_evidence", unique: true
  end

  create_table "checkout_attempts", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "plan", null: false
    t.string "status", default: "open", null: false
    t.string "stripe_session_id", limit: 255
    t.datetime "expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "stripe_price_id", limit: 255
    t.string "public_id", limit: 36
    t.string "stripe_subscription_id", limit: 255
    t.index ["public_id"], name: "index_checkout_attempts_on_public_id", unique: true
    t.index ["stripe_session_id"], name: "index_checkout_attempts_on_stripe_session_id", unique: true
    t.index ["user_id", "livemode"], name: "index_checkout_attempts_one_open", unique: true, where: "((status)::text = 'open'::text)"
    t.index ["user_id"], name: "index_checkout_attempts_on_user_id"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying, 'complete'::character varying, 'expired'::character varying, 'missing'::character varying]::text[])", name: "valid_checkout_status"
  end

  create_table "checkout_requests", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "plan", null: false
    t.jsonb "params", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "livemode"], name: "index_checkout_requests_on_user_id_and_livemode", unique: true
  end

  create_table "email_change_notices", force: :cascade do |t|
    t.string "email_address", limit: 254, null: false
    t.datetime "available_at", null: false
    t.integer "attempts", default: 0, null: false
    t.index ["available_at"], name: "index_email_change_notices_on_available_at"
  end

  create_table "gate_codes", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.string "token_digest", limit: 64, null: false
    t.string "host", limit: 253, null: false
    t.string "role", null: false
    t.datetime "expires_at", null: false
    t.index ["expires_at"], name: "index_gate_codes_on_expires_at"
    t.index ["token_digest"], name: "index_gate_codes_on_token_digest", unique: true
    t.index ["user_id"], name: "index_gate_codes_on_user_id"
    t.check_constraint "role::text = ANY (ARRAY['owner'::character varying, 'admin'::character varying]::text[])", name: "valid_gate_code_role"
  end

  create_table "hosting_call_nonces", id: { type: :string, limit: 64 }, force: :cascade do |t|
    t.datetime "expires_at", null: false
    t.index ["expires_at"], name: "index_hosting_call_nonces_on_expires_at"
  end

  create_table "hosting_renames", force: :cascade do |t|
    t.uuid "rename_id", null: false
    t.string "app_id", limit: 12, null: false
    t.string "prefix", limit: 42, null: false
    t.string "from_name", limit: 63, null: false
    t.string "state", default: "pending", null: false
    t.string "outcome", limit: 63
    t.string "last_error", limit: 63
    t.datetime "available_at", null: false
    t.integer "attempts", default: 0, null: false
    t.datetime "created_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.datetime "finished_at"
    t.boolean "allow_brand", default: false, null: false
    t.index ["app_id"], name: "index_hosting_renames_on_app_id", unique: true
    t.index ["available_at"], name: "index_hosting_renames_on_available_at"
    t.index ["rename_id"], name: "index_hosting_renames_on_rename_id", unique: true
    t.check_constraint "state::text = ANY (ARRAY['pending'::character varying, 'done'::character varying, 'refused'::character varying, 'superseded'::character varying, 'gave_up'::character varying]::text[])", name: "valid_hosting_rename_state"
  end

  create_table "hosting_requests", force: :cascade do |t|
    t.uuid "account_id", null: false
    t.string "kind", null: false
    t.string "state"
    t.bigint "version"
    t.datetime "available_at", null: false
    t.integer "attempts", default: 0, null: false
    t.datetime "created_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.index ["account_id", "kind"], name: "index_hosting_requests_on_account_id_and_kind", unique: true
    t.index ["available_at"], name: "index_hosting_requests_on_available_at"
    t.check_constraint "kind::text = 'state'::text AND (state::text = ANY (ARRAY['active'::character varying, 'disabled'::character varying]::text[])) AND version > 0 OR kind::text = 'teardown'::text AND state IS NULL AND version IS NULL", name: "valid_hosting_request"
  end

  create_table "mac_interactions", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.datetime "received_at", null: false
    t.integer "schema_version", null: false
    t.string "app", null: false
    t.string "build", null: false
    t.uuid "recording", null: false
    t.bigint "sequence", null: false
    t.bigint "elapsed_ms", null: false
    t.string "section", null: false
    t.string "kind", null: false
    t.string "control"
    t.bigint "key_window_ms"
    t.bigint "active_ms"
    t.jsonb "details", null: false
    t.index ["received_at"], name: "index_mac_interactions_on_received_at"
    t.index ["recording"], name: "index_mac_interactions_on_recording"
    t.index ["user_id", "recording", "sequence"], name: "index_mac_interactions_on_event", unique: true
  end

  create_table "plan_features", force: :cascade do |t|
    t.string "plan_key"
    t.string "feature", null: false
    t.boolean "enabled", default: true, null: false
    t.integer "max_count"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["feature"], name: "index_plan_features_on_feature_without_plan", unique: true, where: "(plan_key IS NULL)"
    t.index ["plan_key", "feature"], name: "index_plan_features_on_plan_and_feature", unique: true, where: "(plan_key IS NOT NULL)"
    t.check_constraint "max_count IS NULL OR max_count > 0", name: "positive_feature_count"
  end

  create_table "plans", force: :cascade do |t|
    t.string "key", null: false
    t.string "name", null: false
    t.integer "amount_cents", null: false
    t.string "currency", null: false
    t.string "interval", null: false
    t.text "includes", default: [], null: false, array: true
    t.string "support", null: false
    t.integer "position", null: false
    t.boolean "offered", default: true, null: false
    t.string "stripe_price_id", limit: 255
    t.text "former_stripe_price_ids", default: [], null: false, array: true
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_plans_on_key", unique: true
    t.index ["stripe_price_id"], name: "index_plans_on_stripe_price_id", unique: true
    t.check_constraint "\"interval\"::text = 'month'::text", name: "valid_plan_interval"
    t.check_constraint "amount_cents > 0", name: "positive_plan_amount"
    t.check_constraint "currency::text ~ '^[a-z]{3}$'::text", name: "valid_plan_currency"
    t.check_constraint "key::text ~ '^[a-z][a-z0-9_]{1,30}$'::text", name: "valid_plan_key"
  end

  create_table "request_limits", id: :string, force: :cascade do |t|
    t.integer "attempts", null: false
    t.datetime "expires_at", null: false
    t.index ["expires_at"], name: "index_request_limits_on_expires_at"
  end

  create_table "restored_subscription_prices", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "price_id", null: false
    t.string "original_price_id", null: false
    t.index ["livemode", "price_id"], name: "index_restored_subscription_prices_on_livemode_and_price_id", unique: true
    t.index ["user_id"], name: "index_restored_subscription_prices_on_user_id"
  end

  create_table "settings", id: :string, force: :cascade do |t|
    t.integer "value", null: false
    t.check_constraint "value > 0", name: "positive_setting"
  end

  create_table "stripe_customers", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "customer_id", limit: 255, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "stripe_reread_at"
    t.index ["customer_id"], name: "index_stripe_customers_on_customer_id", unique: true
    t.index ["user_id", "livemode"], name: "index_stripe_customers_on_user_id_and_livemode", unique: true
  end

  create_table "stripe_events", id: { type: :string, limit: 255 }, force: :cascade do |t|
    t.string "event_type", null: false
    t.boolean "livemode", null: false
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_stripe_events_on_created_at"
  end

  create_table "subscription_reviews", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "actor", null: false
    t.jsonb "terms", null: false
    t.datetime "created_at", null: false
    t.datetime "consumed_at"
    t.index ["user_id", "livemode", "actor"], name: "index_subscription_reviews_outstanding", unique: true, where: "(consumed_at IS NULL)"
    t.index ["user_id"], name: "index_subscription_reviews_on_user_id"
  end

  create_table "subscription_revocations", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.uuid "user_id"
    t.uuid "actor_id", null: false
    t.boolean "livemode", null: false
    t.string "subscription_id", null: false
    t.string "customer_id", null: false
    t.jsonb "quote", null: false
    t.datetime "reviewed_at", null: false
    t.datetime "revoked_at"
    t.datetime "cleared_at"
    t.string "status", default: "pending", null: false
    t.string "problem"
    t.string "credit_note_id"
    t.string "refund_id"
    t.datetime "available_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "cancel_write_started", default: false
    t.index ["available_at"], name: "index_subscription_revocations_on_available_at", where: "(available_at IS NOT NULL)"
    t.index ["livemode", "customer_id"], name: "index_subscription_revocations_on_livemode_and_customer_id"
    t.index ["livemode", "subscription_id"], name: "index_subscription_revocations_on_livemode_and_subscription_id", unique: true
    t.index ["user_id"], name: "index_subscription_revocations_on_user_id"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying, 'succeeded'::character varying, 'failed'::character varying, 'needs_review'::character varying]::text[])", name: "valid_revocation_status"
  end

  create_table "subscriptions", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "stripe_subscription_id", limit: 255, null: false
    t.datetime "stripe_created_at", null: false
    t.string "plan"
    t.string "status", null: false
    t.datetime "current_period_end"
    t.boolean "cancel_at_period_end", default: false, null: false
    t.datetime "cancel_at"
    t.datetime "ended_at"
    t.string "failed_invoice_id", limit: 255
    t.integer "failed_amount_cents"
    t.string "failed_currency", limit: 3
    t.datetime "first_failed_at"
    t.datetime "payment_due_by"
    t.string "payment_method_kind"
    t.string "card_brand"
    t.string "card_last4", limit: 4
    t.integer "card_exp_month"
    t.integer "card_exp_year"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "sync_version", default: 0, null: false
    t.datetime "started_at"
    t.datetime "current_period_start"
    t.datetime "cancellation_requested_at"
    t.bigint "amount_cents"
    t.string "currency", limit: 3
    t.string "interval"
    t.integer "interval_count"
    t.boolean "collection_paused", default: false, null: false
    t.string "grant_funded_plan"
    t.datetime "grant_ends_at"
    t.index ["stripe_subscription_id"], name: "index_subscriptions_on_stripe_subscription_id", unique: true
    t.index ["user_id", "livemode"], name: "index_subscriptions_on_user_id_and_livemode", unique: true
  end

  create_table "user_sessions", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.string "kind", null: false
    t.string "token_digest", limit: 64, null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.index ["expires_at"], name: "index_user_sessions_on_expires_at"
    t.index ["token_digest"], name: "index_user_sessions_on_token_digest", unique: true
    t.index ["user_id"], name: "index_user_sessions_on_user_id"
    t.check_constraint "kind::text = ANY (ARRAY['browser'::character varying, 'native'::character varying]::text[])", name: "valid_session_kind"
  end

  create_table "users", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.string "email_address", limit: 254, null: false
    t.string "password_digest", null: false
    t.datetime "verified_at"
    t.datetime "disabled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "role", default: "user", null: false
    t.string "first_name"
    t.string "last_name"
    t.bigint "sign_in_count", default: 0, null: false
    t.datetime "last_sign_in_at"
    t.boolean "stripe_email_pending", default: false, null: false
    t.bigint "email_revision", default: 0, null: false
    t.bigint "hosting_state_version", default: 0, null: false
    t.index "lower((first_name)::text) text_pattern_ops", name: "index_users_on_first_name_prefix"
    t.index "lower((last_name)::text) text_pattern_ops", name: "index_users_on_last_name_prefix"
    t.index ["email_address"], name: "index_users_on_email_address", unique: true
    t.index ["email_address"], name: "index_users_on_email_prefix", opclass: :text_pattern_ops
    t.check_constraint "role::text = ANY (ARRAY['user'::character varying, 'admin'::character varying]::text[])", name: "valid_account_role"
  end

  create_table "workspace_grants", force: :cascade do |t|
    t.bigint "user_session_id", null: false
    t.string "token_digest", limit: 64, null: false
    t.datetime "expires_at", null: false
    t.index ["expires_at"], name: "index_workspace_grants_on_expires_at"
    t.index ["token_digest"], name: "index_workspace_grants_on_token_digest", unique: true
    t.index ["user_session_id"], name: "index_workspace_grants_on_user_session_id"
  end

  add_foreign_key "account_mail_requests", "users", on_delete: :cascade
  add_foreign_key "active_storage_attachments", "active_storage_blobs", column: "blob_id"
  add_foreign_key "active_storage_variant_records", "active_storage_blobs", column: "blob_id"
  add_foreign_key "billing_activities", "users", on_delete: :cascade
  add_foreign_key "checkout_attempts", "plans", column: "plan", primary_key: "key"
  add_foreign_key "checkout_attempts", "users"
  add_foreign_key "checkout_requests", "plans", column: "plan", primary_key: "key"
  add_foreign_key "checkout_requests", "users", on_delete: :cascade
  add_foreign_key "gate_codes", "users", on_delete: :cascade
  add_foreign_key "mac_interactions", "users", on_delete: :cascade
  add_foreign_key "plan_features", "plans", column: "plan_key", primary_key: "key"
  add_foreign_key "restored_subscription_prices", "users", on_delete: :cascade
  add_foreign_key "stripe_customers", "users"
  add_foreign_key "subscription_reviews", "users", on_delete: :cascade
  add_foreign_key "subscription_revocations", "users", on_delete: :nullify
  add_foreign_key "subscriptions", "plans", column: "plan", primary_key: "key"
  add_foreign_key "subscriptions", "users"
  add_foreign_key "user_sessions", "users", on_delete: :cascade
  add_foreign_key "workspace_grants", "user_sessions", on_delete: :cascade
end
