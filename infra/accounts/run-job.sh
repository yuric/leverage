#!/usr/bin/env bash
# Run and check a single Leverage accounts release task.
set -euo pipefail
: "${AWS_PROFILE:?Set the authorized AWS CLI profile}"
aws_cmd=(aws --profile "$AWS_PROFILE" --region us-east-1)
[[ "$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)" == 138035228493 ]]
case "${1:-}" in
  bootstrap) task=BootstrapTask; overrides='{}' ;;
  migrate) task=WebTask; overrides='{"containerOverrides":[{"name":"web","command":["bin/rails","db:migrate"]}]}' ;;
  check) task=WebTask; overrides='{"containerOverrides":[{"name":"web","command":["bin/rails","runner","abort unless ActiveRecord::Base.connection.select_value(%q{SELECT current_user}) == %q{leverage_app}; abort if ActiveRecord::Base.connection_pool.migration_context.needs_migration?; puts %q{Account migrations and role verified}"]}]}' ;;
  *) echo 'Choose bootstrap, migrate or check.' >&2; exit 2 ;;
esac

stack_output() {
  "${aws_cmd[@]}" cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text
}
definition=$(stack_output leverage-accounts-production "$task")
tasks_group=$(stack_output leverage-accounts-data TasksSecurityGroup)
network="awsvpcConfiguration={subnets=[subnet-02c915cda2678f80c,subnet-0d798df4179d633f7],securityGroups=[$tasks_group],assignPublicIp=ENABLED}"
result=$("${aws_cmd[@]}" ecs run-task --cluster leverage-accounts-production --task-definition "$definition" \
  --launch-type FARGATE --platform-version 1.4.0 --network-configuration "$network" --overrides "$overrides")
task_arn=$(jq -er '.tasks[0].taskArn' <<<"$result") || { jq -c '.failures' <<<"$result" >&2; exit 1; }
"${aws_cmd[@]}" ecs wait tasks-stopped --cluster leverage-accounts-production --tasks "$task_arn"
result=$("${aws_cmd[@]}" ecs describe-tasks --cluster leverage-accounts-production --tasks "$task_arn")
jq -c '.tasks[] | {taskArn,stopCode,stoppedReason,containers:[.containers[]|{name,exitCode,reason}]}' <<<"$result"
jq -e '(.tasks | length) == 1 and (.tasks[0].containers | length) == 1 and .tasks[0].containers[0].exitCode == 0' <<<"$result" >/dev/null
