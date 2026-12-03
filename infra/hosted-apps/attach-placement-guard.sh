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
#                                      network stack's IDs, then check. A stack
#                                      made from an earlier organization.yaml,
#                                      without the four parameters, gets the
#                                      organization.yaml beside this script in
#                                      the same update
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
template=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/organization.yaml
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

# The stack's own parameters. A stack that has the four keeps its template.
# One made from an earlier organization.yaml (which had the subnets as one
# list, AppsSubnetIds) cannot be given them, and cannot be given the current
# template alone either: with its VPC set and the new subnet parameters at
# their empty defaults, the template's rules refuse it. So that stack gets
# the organization.yaml beside this script and the four IDs in one update.
read -r -a stack_keys <<<"$("${management[@]}" cloudformation describe-stacks --stack-name "$organization_stack" \
  --query 'Stacks[0].Parameters[].ParameterKey')"
has() {
  local wanted=$1 key
  shift
  for key in "$@"; do [[ "$key" == "$wanted" ]] && return 0; done
  return 1
}
source=(--use-previous-template)
keys=("${stack_keys[@]}")
for parameter in "${parameters[@]}"; do
  if ! has "$parameter" "${stack_keys[@]}"; then
    [[ -r "$template" ]] || fail "the organization stack lacks $parameter, and $template is not there to update it with"
    source=(--template-body "file://$template")
    # The template's parameters: the names two spaces in, under Parameters.
    read -r -a keys <<<"$(awk '/^Parameters:/ {on = 1; next} /^[^ #]/ {on = 0} on && /^  [A-Za-z0-9]+:/ {sub(":.*", ""); printf "%s ", $1}' "$template")"
    break
  fi
done
for parameter in "${parameters[@]}"; do
  has "$parameter" "${keys[@]}" || fail "$template has no $parameter parameter"
done

# The four are the network's. Every other parameter keeps its value, and
# one the stack never had takes the template's default.
arguments=()
for key in "${keys[@]}"; do
  argument=
  has "$key" "${stack_keys[@]}" && argument="ParameterKey=$key,UsePreviousValue=true"
  for i in "${!parameters[@]}"; do
    [[ "$key" == "${parameters[$i]}" ]] && argument="ParameterKey=$key,ParameterValue=${network[$i]}"
  done
  [[ -n "$argument" ]] && arguments+=("$argument")
done

"${management[@]}" cloudformation update-stack --stack-name "$organization_stack" \
  "${source[@]}" --parameters "${arguments[@]}" >/dev/null
"${management[@]}" cloudformation wait stack-update-complete --stack-name "$organization_stack"
compare
printf 'PlacementGuard: %s\n' "$("${management[@]}" cloudformation describe-stacks --stack-name "$organization_stack" \
  --query "Stacks[0].Outputs[?OutputKey=='PlacementGuard'].OutputValue | [0]")"
