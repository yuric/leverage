#!/usr/bin/env bash
# Run and check a single Leverage accounts task.
set -euo pipefail
: "${AWS_PROFILE:?Set the authorized AWS CLI profile}"
aws_cmd=(aws --profile "$AWS_PROFILE" --region us-east-1)
case "${1:-}/$#" in
  bootstrap/3|migrate/3|check/3|check/1|make-admin/1|sync-stripe-emails/1|close-checkout-requests/1|backfill-billing-history/1) ;;
  *) echo 'Use bootstrap or migrate with SHA DIGEST, check [SHA DIGEST], make-admin, sync-stripe-emails, close-checkout-requests or backfill-billing-history.' >&2; exit 2 ;;
esac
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
    trap 'rm -f "$override_file"' EXIT
    export EMAIL
    jq -nce '{containerOverrides:[{name:"web",command:["bin/rails","accounts:make_admin"],environment:[{name:"EMAIL",value:$ENV.EMAIL}]}]}' > "$override_file"
    overrides="file://$override_file"
    ;;
  *) echo 'Choose bootstrap, migrate, check, make-admin, sync-stripe-emails, close-checkout-requests or backfill-billing-history.' >&2; exit 2 ;;
esac
[[ "$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)" == 138035228493 ]]

stack_output() {
  "${aws_cmd[@]}" cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text
}
definition=$(stack_output leverage-accounts-production "$task")
if (( $# == 3 )); then
  image=$("$(dirname "$0")/release.sh" verify "$2" "$3")
  deployed=$("${aws_cmd[@]}" ecs describe-task-definition --task-definition "$definition" --output json)
fi
if [[ "$1" == bootstrap ]]; then
  jq -e --arg image "$image" '[.taskDefinition.containerDefinitions[].image] == [$image]' \
    <<<"$deployed" >/dev/null || { echo 'Bootstrap task differs from the verified image.' >&2; exit 1; }
elif (( $# == 3 )); then
  # Run the candidate with the serving web task's network and credentials.
  candidate=$(jq -ce --arg image "$image" '.taskDefinition
      | select((.containerDefinitions | length) == 1 and .containerDefinitions[0].name == "web")
      | del(.taskDefinitionArn,.revision,.status,.requiresAttributes,.compatibilities,.registeredAt,.registeredBy,.deregisteredAt)
      | .family = "leverage-accounts-production-migrate"
      | .containerDefinitions[0].image = $image' <<<"$deployed")
  definition=$("${aws_cmd[@]}" ecs register-task-definition --cli-input-json "$candidate" \
    --query taskDefinition.taskDefinitionArn --output text)
  trap '"${aws_cmd[@]}" ecs deregister-task-definition --task-definition "$definition" >/dev/null' EXIT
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
