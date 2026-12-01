#!/usr/bin/env bash
# Read only. Inspect the protected source and its current restorable window.
set -euo pipefail
: "${AWS_PROFILE:?Set the authorized AWS CLI profile}"
aws_cmd=(aws --profile "$AWS_PROFILE" --region us-east-1)
[[ "$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)" == 138035228493 ]]
source_id=leverage-accounts-production
metadata=$("${aws_cmd[@]}" rds describe-db-instances --db-instance-identifier "$source_id" \
  --query 'DBInstances[0].{status:DBInstanceStatus,engine:Engine,publiclyAccessible:PubliclyAccessible,encrypted:StorageEncrypted,deletionProtection:DeletionProtection,retention:BackupRetentionPeriod,network:DBSubnetGroup.DBSubnetGroupName}')
jq . <<<"$metadata"
jq -e '.status == "available" and .engine == "postgres" and .publiclyAccessible == false and .encrypted and .deletionProtection and .retention >= 14' <<<"$metadata" >/dev/null
window=$("${aws_cmd[@]}" rds describe-db-instance-automated-backups --db-instance-identifier "$source_id" \
  --query 'DBInstanceAutomatedBackups[?Status==`active`].RestoreWindow | [0]')
jq . <<<"$window"
jq -e '.EarliestTime != null and .LatestTime != null and .LatestTime >= .EarliestTime' <<<"$window" >/dev/null
