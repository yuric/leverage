# Hosted apps (PRD FR-170 to FR-188, Data model): a review round of a task
# with Deploy a live app records its work snapshot's hash and path; the
# deploy action records its image digest, the push grant of its last start
# and, from its receipt, the app's address. The action kind deploy, the
# action state awaiting_build, the helper request kinds and the three hold
# reasons are text the contract lists, with no constraint of their own,
# like every other kind and state. A hold of one of the three hosted apps
# reasons is unique on a task while it is open (decisions.md, the
# re-review, N6).
class AddHostedApps < ActiveRecord::Migration[8.1]
  DIGEST = "'^[0-9a-f]{64}$'".freeze
  HOSTED_REASONS = "'snapshot_failed'::text, 'build_unavailable'::text, 'deploy_failed'::text".freeze

  def change
    add_column :reviews, :snapshot_hash, :text
    add_column :reviews, :snapshot_path, :text
    add_check_constraint :reviews, "snapshot_hash IS NULL OR snapshot_hash ~ #{DIGEST}", name: "reviews_snapshot_hash_is_sha256"
    add_check_constraint :reviews, "(snapshot_hash IS NULL) = (snapshot_path IS NULL)", name: "reviews_snapshot_hash_with_path"

    add_column :actions, :image_digest, :text
    add_column :actions, :grant_id, :text
    add_column :actions, :app_address, :text
    add_check_constraint :actions, "image_digest IS NULL OR image_digest ~ #{DIGEST}", name: "actions_image_digest_is_sha256"
    add_check_constraint :actions, "app_address IS NULL OR app_address ~ '^https://'", name: "actions_app_address_is_https"
    add_check_constraint :actions,
      "kind = 'deploy' OR (image_digest IS NULL AND grant_id IS NULL AND app_address IS NULL)",
      name: "actions_hosted_fields_only_on_a_deploy"

    add_index :holds, %i[task_id reason], unique: true, name: "index_holds_one_open_hosted_reason_per_task",
      where: "closed_at IS NULL AND reason = ANY (ARRAY[#{HOSTED_REASONS}])"
  end
end
