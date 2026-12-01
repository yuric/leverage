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

ActiveRecord::Schema[8.1].define(version: 2026_11_30_000002) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "account_deletion_notices", force: :cascade do |t|
    t.string "email_address", limit: 254, null: false
    t.datetime "available_at", null: false
    t.integer "attempts", default: 0, null: false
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
    t.check_constraint "purpose::text = ANY (ARRAY['verify'::character varying::text, 'recover'::character varying::text])", name: "valid_mail_purpose"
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
    t.index ["stripe_session_id"], name: "index_checkout_attempts_on_stripe_session_id", unique: true
    t.index ["user_id", "livemode"], name: "index_checkout_attempts_one_open", unique: true, where: "((status)::text = 'open'::text)"
    t.index ["user_id"], name: "index_checkout_attempts_on_user_id"
    t.check_constraint "plan::text = ANY (ARRAY['starter'::character varying, 'plus'::character varying, 'pro'::character varying]::text[])", name: "valid_checkout_plan"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying, 'complete'::character varying, 'expired'::character varying]::text[])", name: "valid_checkout_status"
  end

  create_table "request_limits", id: :string, force: :cascade do |t|
    t.integer "attempts", null: false
    t.datetime "expires_at", null: false
    t.index ["expires_at"], name: "index_request_limits_on_expires_at"
  end

  create_table "stripe_customers", force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "livemode", null: false
    t.string "customer_id", limit: 255, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["customer_id"], name: "index_stripe_customers_on_customer_id", unique: true
    t.index ["user_id", "livemode"], name: "index_stripe_customers_on_user_id_and_livemode", unique: true
  end

  create_table "stripe_events", id: { type: :string, limit: 255 }, force: :cascade do |t|
    t.string "event_type", null: false
    t.boolean "livemode", null: false
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_stripe_events_on_created_at"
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
    t.index ["stripe_subscription_id"], name: "index_subscriptions_on_stripe_subscription_id", unique: true
    t.index ["user_id", "livemode"], name: "index_subscriptions_on_user_id_and_livemode", unique: true
    t.check_constraint "plan IS NULL OR (plan::text = ANY (ARRAY['starter'::character varying, 'plus'::character varying, 'pro'::character varying]::text[]))", name: "valid_subscription_plan"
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
    t.check_constraint "kind::text = ANY (ARRAY['browser'::character varying::text, 'native'::character varying::text])", name: "valid_session_kind"
  end

  create_table "users", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.string "email_address", limit: 254, null: false
    t.string "password_digest", null: false
    t.datetime "verified_at"
    t.datetime "disabled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email_address"], name: "index_users_on_email_address", unique: true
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
  add_foreign_key "checkout_attempts", "users"
  add_foreign_key "stripe_customers", "users"
  add_foreign_key "subscriptions", "users"
  add_foreign_key "user_sessions", "users", on_delete: :cascade
  add_foreign_key "workspace_grants", "user_sessions", on_delete: :cascade
end
