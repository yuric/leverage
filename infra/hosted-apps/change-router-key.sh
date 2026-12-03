#!/usr/bin/env bash
# Changes the router's key with no 403, or moves a service stack made with
# key slots to a pinned version (README, Changing the key).
#
# The router reads its secret at the version the service stack's
# RouterKeyVersion pins, and accepts the origin header of the version in
# PreviousRouterKeyVersion too. A change writes a new version of the
# secret, which changes nothing by itself, then makes two service stack
# updates:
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
# Every version the stack names carries a staging label of the script's
# own (leverage-router-current, leverage-router-previous), and a version
# about to be named carries leverage-router-next, so Secrets Manager never
# deletes one as versions accumulate. The labels follow the stack after
# each update; a run that stopped leaves them on, and the next run first
# moves them to what the stack names, which releases the rest.
#
# A stack with PreviousRouterKeyVersion set holds a change that did not
# finish: the script then finishes it (step 2) and stops.
#
#   AWS_PROFILE=<apps account profile> change-router-key.sh
#   AWS_PROFILE=<apps account profile> change-router-key.sh --migrate
#
# --migrate moves a stack that has RouterKeySlot to RouterKeyVersion with
# the key the router uses now, from slot a or slot b, and the
# service.yaml beside this script; OriginSecret and every other parameter
# keep their values, so nothing changes for CloudFront.
set -euo pipefail
: "${AWS_PROFILE:?Set AWS_PROFILE to the AWS CLI profile of the apps account}"
mode=${1:-change}
if [[ $# -gt 1 || ($mode != change && $mode != --migrate) ]]; then
  echo "usage: change-router-key.sh [--migrate]" >&2
  exit 2
fi
template=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/service.yaml
stack=leverage-hosting-service
secret=leverage-hosting/router
umask 077
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"

aws_() { aws --profile "$AWS_PROFILE" --region us-east-1 "$@"; }

# Reads the stack once into status, current, previous, slot and
# distribution. A failed read stops the script: an empty value is only
# ever one the stack holds.
read_stack() {
  rm -f stack.json stack.fields
  aws_ cloudformation describe-stacks --stack-name "$stack" --output json >stack.json
  python3 -I -c 'import json, re
s = json.load(open("stack.json"))["Stacks"][0]
p = {x["ParameterKey"]: x.get("ParameterValue", "") for x in s.get("Parameters", [])}
o = {x["OutputKey"]: x["OutputValue"] for x in s.get("Outputs", [])}
row = [s["StackStatus"], p.get("RouterKeyVersion", ""), p.get("PreviousRouterKeyVersion", ""),
       p.get("RouterKeySlot", ""), o.get("DistributionId", "")]
forms = [r"[A-Z_]+", r"([0-9A-Za-z-]{32,64})?", r"([0-9A-Za-z-]{32,64})?", r"[ab]?", r"[0-9A-Z]*"]
if not all(re.fullmatch(f, v) for f, v in zip(forms, row)):
    raise SystemExit("the service stack has a value of an unexpected form")
open("stack.fields", "x").write("|".join(row) + "\n")'
  IFS='|' read -r status current previous slot distribution <stack.fields
}

# Puts leverage-router-current on $1, leverage-router-previous on $2 and
# leverage-router-next on $3, each taken off any other version; an empty
# argument takes the label off.
label_versions() {
  rm -f secret.json moves.fields
  aws_ secretsmanager describe-secret --secret-id "$secret" --output json >secret.json
  CURRENT="$1" PREVIOUS="$2" NEXT="${3:-}" python3 -I -c 'import json, os
stages = json.load(open("secret.json")).get("VersionIdsToStages", {})
want = {"leverage-router-current": os.environ["CURRENT"], "leverage-router-previous": os.environ["PREVIOUS"],
        "leverage-router-next": os.environ["NEXT"]}
with open("moves.fields", "x") as moves:
    for label, to in want.items():
        held = [v for v, labels in stages.items() if label in labels]
        held = held[0] if held else ""
        if held != to:
            moves.write("|".join([label, to or "-", held or "-"]) + "\n")'
  local label to from args
  while IFS='|' read -r label to from <&3; do
    args=()
    [[ $to != - ]] && args+=(--move-to-version-id "$to")
    [[ $from != - ]] && args+=(--remove-from-version-id "$from")
    aws_ secretsmanager update-secret-version-stage --secret-id "$secret" --version-stage "$label" "${args[@]}"
  done 3<moves.fields
}

# One update of the service stack, every parameter not named keeping its
# value: update <expected current> <expected previous> <expected slot>
# <new current> <new previous> [origin secret]. With TEMPLATE set, the
# update uses that template and drops RouterKeySlot.
update() {
  local expected="$1|$2|$3" name
  name="router-key-$(date +%s)-$$"
  rm -f parameters.json
  CURRENT="$4" PREVIOUS="$5" ORIGIN="${6:-}" NEW_TEMPLATE="${TEMPLATE:-}" python3 -I -c 'import json, os
change = {"RouterKeyVersion": os.environ["CURRENT"], "PreviousRouterKeyVersion": os.environ["PREVIOUS"]}
if os.environ["ORIGIN"]:
    change["OriginSecret"] = os.environ["ORIGIN"]
drop = {"RouterKeySlot"} if os.environ["NEW_TEMPLATE"] else set()
keys = [p["ParameterKey"] for p in json.load(open("stack.json"))["Stacks"][0]["Parameters"]]
params = [{"ParameterKey": k, "ParameterValue": change[k]} if k in change else {"ParameterKey": k, "UsePreviousValue": True}
          for k in keys if k not in drop]
params += [{"ParameterKey": k, "ParameterValue": v} for k, v in change.items() if k not in keys]
open("parameters.json", "x").write(json.dumps(params))'
  local source=(--use-previous-template)
  [[ -n ${TEMPLATE:-} ]] && source=(--template-body "file://$TEMPLATE")
  aws_ cloudformation create-change-set --stack-name "$stack" --change-set-name "$name" \
    "${source[@]}" --parameters file://parameters.json --output text --query Id >/dev/null
  aws_ cloudformation wait change-set-create-complete --stack-name "$stack" --change-set-name "$name"
  read_stack
  if [[ "$current|$previous|$slot" != "$expected" ]]; then
    aws_ cloudformation delete-change-set --stack-name "$stack" --change-set-name "$name"
    echo "the service stack's key changed meanwhile; stop" >&2
    exit 1
  fi
  aws_ cloudformation execute-change-set --stack-name "$stack" --change-set-name "$name"
  aws_ cloudformation wait stack-update-complete --stack-name "$stack"
  read_stack
}

read_stack
case "$status" in
  *_COMPLETE) ;;
  *) echo "the service stack is $status; stop" >&2; exit 1 ;;
esac

if [[ $mode == --migrate ]]; then
  [[ -z $current && -n $slot ]] || { echo "the service stack has no RouterKeySlot to move from; stop" >&2; exit 1; }
  # The key the router uses now: the current version of its slot's secret.
  if [[ $slot == a ]]; then source_secret=$secret; else source_secret=leverage-hosting/router-b; fi
  aws_ secretsmanager get-secret-value --secret-id "$source_secret" --output json >source.json
  python3 -I -c 'import json, re
value = json.load(open("source.json"))
key = json.loads(value["SecretString"])["key"]
if not re.fullmatch(r"[0-9A-Za-z]{64}", key) or not re.fullmatch(r"[0-9A-Za-z-]{32,64}", value["VersionId"]):
    raise SystemExit("the slot holds no key of the expected form")
open("router-key.json", "x").write(json.dumps({"key": key}))
open("source-version.txt", "x").write(value["VersionId"])'
  if [[ $slot == a ]]; then
    version=$(<source-version.txt)
  else
    # Slot b's key, copied into a version of the secret the router keeps.
    version=$(aws_ secretsmanager put-secret-value --secret-id "$secret" --secret-string file://router-key.json \
      --version-stages leverage-router-next --output text --query VersionId)
    [[ $version =~ ^[0-9A-Za-z-]{32,64}$ ]] || { echo "Secrets Manager gave no version ID; stop" >&2; exit 1; }
  fi
  label_versions "$version" "" ""
  TEMPLATE=$template update "" "" "$slot" "$version" ""
  label_versions "$current" ""
  echo "moved from slot $slot to version $current; now update the roles stack, then the data stack"
  exit 0
fi

[[ -n $current ]] || { echo "the service stack pins no RouterKeyVersion; run with --migrate; stop" >&2; exit 1; }
# Protect what the stack names, and release labels a stopped run left.
label_versions "$current" "$previous"

if [[ -n $previous ]]; then
  aws_ cloudfront wait distribution-deployed --id "$distribution"
  update "$current" "$previous" "" "$current" ""
  label_versions "$current" ""
  echo "finished the change to version $current; run again for a new key"
  exit 0
fi

python3 -I -c 'import json, secrets
open("router-key.json", "x").write(json.dumps({"key": secrets.token_hex(32)}))'
origin=$(python3 -I -c 'import json, hmac, hashlib
key = json.load(open("router-key.json"))["key"].encode()
print(hmac.new(key, b"origin", hashlib.sha256).hexdigest())')
# A new version of the secret, labelled so it is kept, which the router
# reads only once the stack names it.
next=$(aws_ secretsmanager put-secret-value --secret-id "$secret" --secret-string file://router-key.json \
  --version-stages leverage-router-next --output text --query VersionId)
[[ $next =~ ^[0-9A-Za-z-]{32,64}$ ]] || { echo "Secrets Manager gave no version ID; stop" >&2; exit 1; }
old=$current
label_versions "$old" "$old" "$next"
update "$old" "" "" "$next" "$old" "$origin"
label_versions "$next" "$old"
aws_ cloudfront wait distribution-deployed --id "$distribution"
update "$next" "$old" "" "$next" ""
label_versions "$next" ""
echo "now on version $next"
