#!/usr/bin/env bash
# Changes the router's key with no 403 (README, Changing the key).
#
# The router reads its secret at the version the service stack's
# RouterKeyVersion pins, and accepts the origin header of the version in
# PreviousRouterKeyVersion too. This writes a new version of the secret,
# which changes nothing by itself, then makes two service stack updates:
#
#   1. RouterKeyVersion becomes the new version, PreviousRouterKeyVersion
#      the one before it, and OriginSecret the new version's header. The
#      router is updated before CloudFront, which depends on it, so it
#      takes both headers before any edge location sends the new one.
#   2. Once the distribution is deployed, PreviousRouterKeyVersion is
#      cleared, and the previous header is refused again.
#
# Each update is a change set, executed only if the stack still has the
# versions read before it was made; CloudFormation refuses to execute a
# change set made before another update of the stack. A second operator's
# change can therefore stop this one, but never leave the router and
# CloudFront on keys that do not match.
#
# A stack with PreviousRouterKeyVersion set holds a change that did not
# finish: the script then finishes it (step 2) and stops.
#
#   AWS_PROFILE=<apps account profile> change-router-key.sh
set -euo pipefail
: "${AWS_PROFILE:?Set AWS_PROFILE to the AWS CLI profile of the apps account}"
if [[ $# -ne 0 ]]; then
  echo "usage: change-router-key.sh" >&2
  exit 2
fi
stack=leverage-hosting-service
secret=leverage-hosting/router
umask 077
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"

aws_() { aws --profile "$AWS_PROFILE" --region us-east-1 "$@"; }
parameter() {
  local value
  value=$(aws_ cloudformation describe-stacks --stack-name "$stack" --output text \
    --query "Stacks[0].Parameters[?ParameterKey=='$1'].ParameterValue | [0]")
  [[ $value == None ]] && value=
  printf '%s' "$value"
}

# One update of the service stack's three key parameters, the rest kept:
# update <expected current> <expected previous> <new current> <new previous> [origin secret]
update() {
  local expected_current=$1 expected_previous=$2 name
  name="router-key-$(date +%s)-$$"
  aws_ cloudformation describe-stacks --stack-name "$stack" --output json |
    CURRENT="$3" PREVIOUS="$4" ORIGIN="${5:-}" python3 -I -c 'import json, os, sys
change = {"RouterKeyVersion": os.environ["CURRENT"], "PreviousRouterKeyVersion": os.environ["PREVIOUS"]}
if os.environ["ORIGIN"]:
    change["OriginSecret"] = os.environ["ORIGIN"]
params = [{"ParameterKey": p["ParameterKey"], "ParameterValue": change[p["ParameterKey"]]}
          if p["ParameterKey"] in change else {"ParameterKey": p["ParameterKey"], "UsePreviousValue": True}
          for p in json.load(sys.stdin)["Stacks"][0]["Parameters"]]
open("parameters.json", "w").write(json.dumps(params))'
  aws_ cloudformation create-change-set --stack-name "$stack" --change-set-name "$name" \
    --use-previous-template --parameters file://parameters.json --output text --query Id >/dev/null
  aws_ cloudformation wait change-set-create-complete --stack-name "$stack" --change-set-name "$name"
  if [[ $(parameter RouterKeyVersion) != "$expected_current" || $(parameter PreviousRouterKeyVersion) != "$expected_previous" ]]; then
    aws_ cloudformation delete-change-set --stack-name "$stack" --change-set-name "$name"
    echo "the service stack's key changed meanwhile; stop" >&2
    exit 1
  fi
  aws_ cloudformation execute-change-set --stack-name "$stack" --change-set-name "$name"
  aws_ cloudformation wait stack-update-complete --stack-name "$stack"
}

wait_for_distribution() {
  local distribution
  distribution=$(aws_ cloudformation describe-stacks --stack-name "$stack" --output text \
    --query "Stacks[0].Outputs[?OutputKey=='DistributionId'].OutputValue | [0]")
  aws_ cloudfront wait distribution-deployed --id "$distribution"
}

status=$(aws_ cloudformation describe-stacks --stack-name "$stack" --output text --query 'Stacks[0].StackStatus')
case "$status" in
  *_COMPLETE) ;;
  *) echo "the service stack is $status; stop" >&2; exit 1 ;;
esac
current=$(parameter RouterKeyVersion)
previous=$(parameter PreviousRouterKeyVersion)
[[ -n $current ]] || { echo "the service stack pins no RouterKeyVersion; stop" >&2; exit 1; }

if [[ -n $previous ]]; then
  wait_for_distribution
  update "$current" "$previous" "$current" ""
  echo "finished the change to version $current; run again for a new key"
  exit 0
fi

python3 -I -c 'import json, secrets
open("router-key.json", "x").write(json.dumps({"key": secrets.token_hex(32)}))'
origin=$(python3 -I -c 'import json, hmac, hashlib
key = json.load(open("router-key.json"))["key"].encode()
print(hmac.new(key, b"origin", hashlib.sha256).hexdigest())')
# A new version of the secret; the router reads it only once the stack
# names it.
next=$(aws_ secretsmanager put-secret-value --secret-id "$secret" \
  --secret-string file://router-key.json --output text --query VersionId)
update "$current" "" "$next" "$current" "$origin"
wait_for_distribution
update "$next" "$current" "$next" ""
echo "now on version $next"
