#!/usr/bin/env bash
# Gives the organization stack the apps network's own IDs, which attaches
# the placement guard (HA-25), or checks that it has them.
#
# The organization stack is in the management account and cannot read the
# network stack, which is in the apps account, so its four network
# parameters are copies. A copy that is not the network's (a subnet of
# another VPC, a mistyped ID) still passes the stack's rules, and makes a
# guard that refuses every app function the deploy worker creates. So the
# IDs are never typed: this reads them from the network stack's outputs
# and passes them on.
#
#   attach-placement-guard.sh          update the organization stack with the
#                                      network stack's IDs, then check
#   attach-placement-guard.sh --check  read only: fail unless the organization
#                                      stack has exactly the network stack's IDs
set -euo pipefail
: "${APPS_PROFILE:?Set APPS_PROFILE to the AWS CLI profile of the apps account}"
: "${MANAGEMENT_PROFILE:?Set MANAGEMENT_PROFILE to the AWS CLI profile of the management account}"
: "${APPS_ACCOUNT_ID:?Set APPS_ACCOUNT_ID to the apps account ID}"
mode=${1:-attach}
if [[ $# -gt 1 || ($mode != attach && $mode != --check) ]]; then
  echo "usage: attach-placement-guard.sh [--check]" >&2
  exit 2
fi
network_stack=leverage-hosting-network
organization_stack=leverage-hosting-organization
apps=(aws --profile "$APPS_PROFILE" --region us-east-1 --output text)
management=(aws --profile "$MANAGEMENT_PROFILE" --region "${MANAGEMENT_REGION:-us-east-1}" --output text)

# The organization stack's parameter, the network stack's output it copies,
# and the form of an ID of that kind.
parameters=(AppsVpcId AppsSubnetAId AppsSubnetBId AppsSecurityGroupId)
outputs=(VpcId SubnetAId SubnetBId AppsSecurityGroupId)
forms=('^vpc-[0-9a-f]{8,17}$' '^subnet-[0-9a-f]{8,17}$' '^subnet-[0-9a-f]{8,17}$' '^sg-[0-9a-f]{8,17}$')

fail() {
  printf 'FAIL  %s\n' "$1" >&2
  exit 1
}

[[ "$("${apps[@]}" sts get-caller-identity --query Account)" == "$APPS_ACCOUNT_ID" ]] ||
  fail "APPS_PROFILE is not the apps account $APPS_ACCOUNT_ID"
guarded=$("${management[@]}" cloudformation describe-stacks --stack-name "$organization_stack" \
  --query "Stacks[0].Outputs[?OutputKey=='AppsAccountId'].OutputValue | [0]")
[[ "$guarded" == "$APPS_ACCOUNT_ID" ]] ||
  fail "the organization stack of MANAGEMENT_PROFILE guards account $guarded, not $APPS_ACCOUNT_ID"

network=()
for i in "${!outputs[@]}"; do
  value=$("${apps[@]}" cloudformation describe-stacks --stack-name "$network_stack" \
    --query "Stacks[0].Outputs[?OutputKey=='${outputs[$i]}'].OutputValue | [0]")
  [[ "$value" =~ ${forms[$i]} ]] || fail "the network stack has no ${outputs[$i]} output (got: $value)"
  network+=("$value")
done

# Prints one line for each parameter; returns 1 if any is not the network's.
compare() {
  local same=0 i value
  for i in "${!parameters[@]}"; do
    value=$("${management[@]}" cloudformation describe-stacks --stack-name "$organization_stack" \
      --query "Stacks[0].Parameters[?ParameterKey=='${parameters[$i]}'].ParameterValue | [0]")
    if [[ "$value" == "${network[$i]}" ]]; then
      printf "ok    %s is the network stack's %s, %s\n" "${parameters[$i]}" "${outputs[$i]}" "$value"
    else
      printf "FAIL  %s is %s, and the network stack's %s is %s\n" \
        "${parameters[$i]}" "${value:-empty}" "${outputs[$i]}" "${network[$i]}" >&2
      same=1
    fi
  done
  return "$same"
}

if [[ $mode == --check ]]; then
  compare || exit 1
  exit 0
fi

if compare 2>/dev/null; then
  echo "The organization stack already has the network stack's IDs."
  exit 0
fi

# Every other parameter keeps its value; the four are the network's.
arguments=()
found=0
for key in $("${management[@]}" cloudformation describe-stacks --stack-name "$organization_stack" \
  --query 'Stacks[0].Parameters[].ParameterKey'); do
  argument="ParameterKey=$key,UsePreviousValue=true"
  for i in "${!parameters[@]}"; do
    if [[ "$key" == "${parameters[$i]}" ]]; then
      argument="ParameterKey=$key,ParameterValue=${network[$i]}"
      found=$((found + 1))
    fi
  done
  arguments+=("$argument")
done
[[ $found -eq ${#parameters[@]} ]] ||
  fail "the organization stack lacks some of: ${parameters[*]}. Update it with the current organization.yaml first"

"${management[@]}" cloudformation update-stack --stack-name "$organization_stack" \
  --use-previous-template --parameters "${arguments[@]}" >/dev/null
"${management[@]}" cloudformation wait stack-update-complete --stack-name "$organization_stack"
compare
printf 'PlacementGuard: %s\n' "$("${management[@]}" cloudformation describe-stacks --stack-name "$organization_stack" \
  --query "Stacks[0].Outputs[?OutputKey=='PlacementGuard'].OutputValue | [0]")"
