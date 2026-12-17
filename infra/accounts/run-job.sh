#!/usr/bin/env bash
# Run and check a single Leverage accounts task.
set -euo pipefail
: "${AWS_PROFILE:?Set the authorized AWS CLI profile}"
aws_cmd=(aws --profile "$AWS_PROFILE" --region us-east-1)
case "${1:-}/$#" in
  bootstrap/3|migrate/3|check/3|check/1|make-admin/1|sync-stripe-emails/1|close-checkout-requests/1|backfill-billing-history/1) ;;
  reapply-deletions/2|reapply-deletions-batch/1) ;;
  *) echo 'Use bootstrap or migrate with SHA DIGEST, check [SHA DIGEST], make-admin, sync-stripe-emails, close-checkout-requests, backfill-billing-history or reapply-deletions RESTORE_POINT.' >&2; exit 2 ;;
esac
override_file=''
temporary_definition=''
cleanup() {
  local job_status=$? cleanup_status=0
  if [[ -n "$override_file" ]]; then
    rm -f "$override_file" || cleanup_status=1
  fi
  if [[ -n "$temporary_definition" ]]; then
    "${aws_cmd[@]}" ecs deregister-task-definition --task-definition "$temporary_definition" >/dev/null || cleanup_status=1
  fi
  if (( job_status == 0 )); then
    job_status=$cleanup_status
  fi
  exit "$job_status"
}
trap cleanup EXIT
# The restore point, and one account deletion line as AccountDeletionLog
# writes it. DELETIONS stays well under ECS's 8 KiB override limit.
restore_format='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
hex='[0-9a-f]'
deletion_format="^ACCOUNT_DELETED id=$hex{8}-$hex{4}-$hex{4}-$hex{4}-$hex{12} at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[.][0-9]{6}Z mac=$hex{64}\$"
deletions_limit=6000
case "${1:-}" in
  bootstrap) task=BootstrapTask; overrides='{}' ;;
  migrate) task=WebTask; overrides='{"containerOverrides":[{"name":"web","command":["sh","-ec","bin/rails db:migrate && bin/rails accounts:seed_plans"]}]}' ;;
  check) task=WebTask; overrides='{"containerOverrides":[{"name":"web","command":["bin/rails","runner","abort unless ActiveRecord::Base.connection.select_value(%q{SELECT current_user}) == %q{leverage_app}; abort if ActiveRecord::Base.connection_pool.migration_context.needs_migration?; puts %q{Account migrations and role verified}"]}]}' ;;
  backfill-billing-history)
    task=WebTask
    overrides='{"containerOverrides":[{"name":"web","command":["bin/rails","billing:backfill_history"]}]}'
    ;;
  sync-stripe-emails)
    task=WebTask
    overrides='{"containerOverrides":[{"name":"web","command":["bin/rails","accounts:sync_stripe_emails"]}]}'
    ;;
  close-checkout-requests)
    task=WebTask
    overrides='{"containerOverrides":[{"name":"web","command":["bin/rails","accounts:close_checkout_requests"]}]}'
    ;;
  make-admin)
    : "${EMAIL:?Set EMAIL to the first admin email address}"
    task=WebTask
    override_file=$(mktemp)
    export EMAIL
    jq -nce '{containerOverrides:[{name:"web",command:["bin/rails","accounts:make_admin"],environment:[{name:"EMAIL",value:$ENV.EMAIL}]}]}' > "$override_file"
    overrides="file://$override_file"
    ;;
  reapply-deletions)
    # Each completed deletion logged one ACCOUNT_DELETED line with the
    # account's ID, the time and a MAC over both; the log outlives the
    # database's backups. Read the lines since a minute before the restore
    # point, for clock skew, keep only those in the exact line format, and
    # send them in batches that fit ECS's 8 KiB override limit. The task
    # verifies each MAC.
    [[ "$2" =~ $restore_format ]] ||
      { echo 'Give the restore point in UTC, as YYYY-MM-DDTHH:MM:SSZ.' >&2; exit 2; }
    [[ "$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)" == 138035228493 ]]
    since=$(jq -nr --arg point "$2" '($point | fromdateiso8601) - 60 | . * 1000')
    logged=$("${aws_cmd[@]}" logs filter-log-events --log-group-name /leverage/accounts/production \
      --start-time "$since" --filter-pattern '"ACCOUNT_DELETED"' --query 'events[].message' --output json)
    selected=$(jq -c --arg format "$deletion_format" --argjson limit "$deletions_limit" '
      [.[] | rtrimstr("\n") | capture("\\A(\\[[^\\]\n]*\\] )*(?<line>" + ($format | ltrimstr("^") | rtrimstr("$")) + ")\\z").line] as $lines
      | {skipped: (length - ($lines | length)),
         batches: ($lines | reduce .[] as $line ([];
           if length > 0 and (.[-1] | utf8bytelength) + 1 + ($line | utf8bytelength) <= $limit
           then .[-1] += "\n" + $line else . + [$line] end))}' <<<"${logged:-[]}")
    skipped=$(jq -r .skipped <<<"$selected")
    (( skipped == 0 )) || echo "Logged lines not in the deletion line format, not sent: $skipped." >&2
    batches=$(jq -c '.batches[]' <<<"$selected")
    [[ -n "$batches" ]] || { echo 'No account deletion is logged since the restore point.'; exit 0; }
    while read -r batch; do
      RESTORE_POINT="$2" DELETIONS="$(jq -r . <<<"$batch")" bash "$0" reapply-deletions-batch
    done <<<"$batches"
    exit 0
    ;;
  reapply-deletions-batch)
    : "${RESTORE_POINT:?Set RESTORE_POINT}" "${DELETIONS:?Set DELETIONS}"
    [[ "$RESTORE_POINT" =~ $restore_format ]] ||
      { echo 'Give the restore point in UTC, as YYYY-MM-DDTHH:MM:SSZ.' >&2; exit 2; }
    (( $(printf %s "$DELETIONS" | wc -c) <= deletions_limit )) ||
      { echo "DELETIONS is longer than $deletions_limit bytes." >&2; exit 2; }
    while IFS= read -r line; do
      [[ "$line" =~ $deletion_format ]] ||
        { echo 'Every line of DELETIONS must be one deletion line in its logged format.' >&2; exit 2; }
    done <<<"$DELETIONS"
    task=WebTask
    override_file=$(mktemp)
    export RESTORE_POINT DELETIONS
    jq -nce '{containerOverrides:[{name:"web",command:["bin/rails","accounts:reapply_deletions"],environment:[
      {name:"RESTORE_POINT",value:$ENV.RESTORE_POINT},{name:"DELETIONS",value:$ENV.DELETIONS}]}]}' > "$override_file"
    overrides="file://$override_file"
    ;;
  *) echo 'Choose bootstrap, migrate, check, make-admin, sync-stripe-emails, close-checkout-requests, backfill-billing-history or reapply-deletions.' >&2; exit 2 ;;
esac
[[ "$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)" == 138035228493 ]]

stack_output() {
  "${aws_cmd[@]}" cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text
}
definition=$(stack_output leverage-accounts-production "$task")
image=''
if (( $# == 3 )); then
  image=$("$(dirname "$0")/release.sh" verify "$2" "$3")
fi
deployed=$("${aws_cmd[@]}" ecs describe-task-definition --task-definition "$definition" --output json)
if [[ "$1" == bootstrap ]]; then
  jq -e --arg image "$image" '[.taskDefinition.containerDefinitions[].image] == [$image]' \
    <<<"$deployed" >/dev/null || { echo 'Bootstrap task differs from the verified image.' >&2; exit 1; }
else
  # Keep the serving web task's network and credentials. Only the web
  # container runs the job, and its command does not start the health endpoint.
  job_definition=$(jq -c --arg image "$image" '.taskDefinition
      | (.containerDefinitions | map(.name) | sort) as $names
      | if $names != ["web"] and $names != ["adapter", "web"] then
          error("The deployed WebTask has unexpected containers.")
        elif $image == "" and $names == ["web"] and .containerDefinitions[0].healthCheck == null then
          null
        else
          del(.taskDefinitionArn,.revision,.status,.requiresAttributes,.compatibilities,.registeredAt,.registeredBy,.deregisteredAt)
          | .family = "leverage-accounts-production-migrate"
          | .containerDefinitions |= [.[] | select(.name == "web") | del(.healthCheck)
              | if $image == "" then . else .image = $image end]
        end' <<<"$deployed")
  if [[ "$job_definition" != null ]]; then
    temporary_definition=$("${aws_cmd[@]}" ecs register-task-definition --cli-input-json "$job_definition" \
      --query taskDefinition.taskDefinitionArn --output text)
    definition=$temporary_definition
  fi
fi
tasks_group=$(stack_output leverage-accounts-data TasksSecurityGroup)
network="awsvpcConfiguration={subnets=[subnet-02c915cda2678f80c,subnet-0d798df4179d633f7],securityGroups=[$tasks_group],assignPublicIp=ENABLED}"
result=$("${aws_cmd[@]}" ecs run-task --cluster leverage-accounts-production --task-definition "$definition" \
  --launch-type FARGATE --platform-version 1.4.0 --network-configuration "$network" --overrides "$overrides")
task_arn=$(jq -er '.tasks[0].taskArn' <<<"$result") || { jq -c '.failures' <<<"$result" >&2; exit 1; }
ecs_task=(--cluster leverage-accounts-production --tasks "$task_arn")
if [[ "$1" == backfill-billing-history ]]; then
  # A history import can outlast the ECS waiter's ten-minute window.
  # Continue with the same task while ECS reports it is still running.
  echo "Checking billing history import $task_arn" >&2
  while ! "${aws_cmd[@]}" ecs wait tasks-stopped "${ecs_task[@]}"; do
    status=$("${aws_cmd[@]}" ecs describe-tasks "${ecs_task[@]}" --query 'tasks[0].lastStatus' --output text)
    case "$status" in
      STOPPED) break ;;
      PROVISIONING|PENDING|ACTIVATING|RUNNING|DEACTIVATING|STOPPING|DEPROVISIONING) continue ;;
      *) echo "Cannot confirm billing history import status for $task_arn." >&2; exit 1 ;;
    esac
  done
else
  "${aws_cmd[@]}" ecs wait tasks-stopped "${ecs_task[@]}"
fi
result=$("${aws_cmd[@]}" ecs describe-tasks --cluster leverage-accounts-production --tasks "$task_arn")
jq -c '.tasks[] | {taskArn,stopCode,stoppedReason,containers:[.containers[]|{name,exitCode,reason}]}' <<<"$result"
jq -e '(.tasks | length) == 1 and (.tasks[0].containers | length) == 1 and .tasks[0].containers[0].exitCode == 0' <<<"$result" >/dev/null
