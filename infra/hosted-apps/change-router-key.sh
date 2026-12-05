#!/usr/bin/env bash
# Changes the router's key with no 403, puts an earlier key back, or moves
# a service stack made with key slots to a pinned version (README, Router
# key).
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
# Each version the stack may name carries a staging label of its own,
# leverage-router-keep-<the first 12 characters of its ID>, so Secrets
# Manager never deletes it as versions accumulate. The label is added
# before the stack names the version, and removed only by a run that has
# just made a successful update of its own and then read, from the stack,
# that it names the version in neither parameter. A run that is stopped,
# or whose change set is refused, removes nothing.
#
# A stack with PreviousRouterKeyVersion set holds a change that did not
# finish: the script then finishes it (step 2) and stops.
#
#   change-router-key.sh                      a new key
#   change-router-key.sh --to <version ID>    back to an earlier version
#   change-router-key.sh --migrate --source-sha <sha> [--concurrency-quota <n>]
#
# --migrate moves a stack that has RouterKeySlot to RouterKeyVersion with
# the key the router uses now, from slot a or slot b, and the checked
# service template and package from the selected source commit.
# For slot b the key is copied into a version
# of leverage-hosting/router that becomes its AWSCURRENT, which is what the
# earlier router reads, so the router finds the right key at every moment
# of the update. OriginSecret and every other parameter keep their values.
# service.yaml requires ConcurrencyQuota, the apps account's granted Lambda
# concurrency quota (README, Web app places): a stack without it needs
# --concurrency-quota, checked before anything is written.
set -euo pipefail
: "${AWS_PROFILE:?Set AWS_PROFILE to the AWS CLI profile of the apps account}"
usage() {
  echo "usage: change-router-key.sh [--to <version ID> | --migrate --source-sha <sha> [--concurrency-quota <n>]]" >&2
  exit 2
}
mode=change target='' source_sha='' quota=''
case "${1:-}" in
  "") [[ $# -eq 0 ]] || usage ;;
  --to) [[ $# -eq 2 ]] || usage; mode=to; target=$2 ;;
  --migrate)
    [[ ($# -eq 3 || $# -eq 5) && $2 == --source-sha && $3 =~ ^[0-9a-f]{40}$ ]] || usage
    mode=migrate source_sha=$3
    if [[ $# -eq 5 ]]; then
      [[ $4 == --concurrency-quota ]] || usage
      quota=$5
    fi
    ;;
  *) usage ;;
esac
[[ -z $quota || $quota =~ ^[1-9][0-9]{0,6}$ ]] || { echo "not a concurrency quota: $quota" >&2; exit 2; }
version_form='^[0-9A-Za-z-]{32,64}$'
[[ $mode != to || $target =~ $version_form ]] || { echo "not a version ID: $target" >&2; exit 2; }
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
stack=leverage-hosting-service
secret=leverage-hosting/router
umask 077
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"

aws_() { aws --profile "$AWS_PROFILE" --region us-east-1 "$@"; }

# Reads the stack's status, versions, slot and distribution, and the
# artifact bucket and role needed for migration. An empty value is only
# ever one the stack holds.
read_stack() {
  rm -f stack.json stack.fields
  aws_ cloudformation describe-stacks --stack-name "$stack" --output json >stack.json
  python3 -I -c 'import json, re
s = json.load(open("stack.json"))["Stacks"][0]
p = {x["ParameterKey"]: x.get("ParameterValue", "") for x in s.get("Parameters", [])}
o = {x["OutputKey"]: x["OutputValue"] for x in s.get("Outputs", [])}
row = [s["StackStatus"], p.get("RouterKeyVersion", ""), p.get("PreviousRouterKeyVersion", ""),
       p.get("RouterKeySlot", ""), o.get("DistributionId", ""), p.get("ArtifactBucket", ""), s.get("RoleARN") or ""]
forms = [r"[A-Z_]+", r"([0-9A-Za-z-]{32,64})?", r"([0-9A-Za-z-]{32,64})?", r"[ab]?", r"[0-9A-Z]*",
         r"[a-z0-9.-]*", r"(arn:aws:iam::[0-9]{12}:role/[\w+=,.@/-]+)?"]
if not all(re.fullmatch(f, v) for f, v in zip(forms, row)):
    raise SystemExit("the service stack has a value of an unexpected form")
open("stack.fields", "x").write("|".join(row) + "\n")'
  IFS='|' read -r status current previous slot distribution artifact_bucket role_arn <stack.fields
}

label_of() { printf 'leverage-router-keep-%s' "${1:0:12}"; }

# Adds the version's own label, unless it has it.
keep() {
  rm -f secret.json
  aws_ secretsmanager describe-secret --secret-id "$secret" --output json >secret.json
  if ! VERSION="$1" LABEL="$(label_of "$1")" python3 -I -c 'import json, os
stages = json.load(open("secret.json")).get("VersionIdsToStages", {})
raise SystemExit(0 if os.environ["LABEL"] in stages.get(os.environ["VERSION"], []) else 1)'; then
    aws_ secretsmanager update-secret-version-stage --secret-id "$secret" \
      --version-stage "$(label_of "$1")" --move-to-version-id "$1"
  fi
}

# Removes a version's label, only right after this run's own successful
# update and only if the stack, read again now, names it nowhere.
release() {
  [[ -n $1 ]] || return 0
  read_stack
  if [[ $1 == "$current" || $1 == "$previous" ]]; then
    return 0
  fi
  aws_ secretsmanager update-secret-version-stage --secret-id "$secret" \
    --version-stage "$(label_of "$1")" --remove-from-version-id "$1"
}

# One update of the service stack, every parameter not named keeping its
# value: update <expected current> <expected previous> <expected slot>
# <new current> <new previous> [origin secret] [template] [artifact file]
# [concurrency quota].
# Only --migrate passes a template, which drops RouterKeySlot.
update() {
  local expected="$1|$2|$3" name template="${7:-}"
  name="router-key-$(date +%s)-$$"
  rm -f parameters.json
  CURRENT="$4" PREVIOUS="$5" ORIGIN="${6:-}" MIGRATE="$template" ARTIFACT="${8:-}" QUOTA="${9:-}" python3 -I -c 'import json, os
change = {"RouterKeyVersion": os.environ["CURRENT"], "PreviousRouterKeyVersion": os.environ["PREVIOUS"]}
if os.environ["ORIGIN"]:
    change["OriginSecret"] = os.environ["ORIGIN"]
if os.environ["ARTIFACT"]:
    with open(os.environ["ARTIFACT"]) as artifact:
        change.update(json.load(artifact))
if os.environ["QUOTA"]:
    change["ConcurrencyQuota"] = os.environ["QUOTA"]
drop = {"RouterKeySlot"} if os.environ["MIGRATE"] else set()
keys = [p["ParameterKey"] for p in json.load(open("stack.json"))["Stacks"][0]["Parameters"]]
params = [{"ParameterKey": k, "ParameterValue": change[k]} if k in change else {"ParameterKey": k, "UsePreviousValue": True}
          for k in keys if k not in drop]
params += [{"ParameterKey": k, "ParameterValue": v} for k, v in change.items() if k not in keys]
open("parameters.json", "x").write(json.dumps(params))'
  local source=(--use-previous-template)
  [[ -n $template ]] && source=(--template-body "file://$template")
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

# A version's key, as router-key.json, and its origin header.
key_of() {
  rm -f value.json router-key.json
  aws_ secretsmanager get-secret-value --secret-id "$1" "${@:2}" --output json >value.json
  python3 -I -c 'import json, re
value = json.load(open("value.json"))
key = json.loads(value["SecretString"])["key"]
if not re.fullmatch(r"[0-9A-Za-z]{64}", key) or not re.fullmatch(r"[0-9A-Za-z-]{32,64}", value["VersionId"]):
    raise SystemExit("the secret holds no key of the expected form")
open("router-key.json", "x").write(json.dumps({"key": key}))
open("version.txt", "w").write(value["VersionId"])'
}

origin_header() {
  python3 -I -c 'import json, hmac, hashlib
key = json.load(open("router-key.json"))["key"].encode()
print(hmac.new(key, b"origin", hashlib.sha256).hexdigest())'
}

read_stack
case "$status" in
  *_COMPLETE) ;;
  *) echo "the service stack is $status; stop" >&2; exit 1 ;;
esac

if [[ $mode == migrate ]]; then
  [[ -z $current && -n $slot ]] || { echo "the service stack has no RouterKeySlot to move from; stop" >&2; exit 1; }
  if [[ -z $quota ]] && ! python3 -I -c 'import json
keys = [p["ParameterKey"] for p in json.load(open("stack.json"))["Stacks"][0].get("Parameters", [])]
raise SystemExit(0 if "ConcurrencyQuota" in keys else 1)'; then
    echo "the service stack has no ConcurrencyQuota: pass --concurrency-quota <the granted quota>; stop" >&2
    exit 1
  fi
  if [[ -z $artifact_bucket || -z $role_arn ]]; then
    echo "the service stack must name an artifact bucket and CloudFormation role; stop" >&2
    exit 1
  fi
  python3 -I "$script_dir/release_service.py" "$source_sha" --artifact-bucket "$artifact_bucket" \
    --role-arn "$role_arn" --stage-artifact "$dir/release"
  if [[ $slot == a ]]; then
    key_of "$secret"
    version=$(<version.txt)
    keep "$version"
  else
    # Slot b's key, copied into a version of the secret the router keeps
    # reading, made its AWSCURRENT for the earlier router during the update.
    key_of leverage-hosting/router-b
    version=$(python3 -I -c 'import uuid; print(uuid.uuid4())')
    aws_ secretsmanager put-secret-value --secret-id "$secret" --secret-string file://router-key.json \
      --client-request-token "$version" --version-stages AWSCURRENT "$(label_of "$version")" \
      --output text --query VersionId >/dev/null
  fi
  update "" "" "$slot" "$version" "" "" "$dir/release/service.yaml" "$dir/release/artifact.json" "$quota"
  echo "moved from slot $slot to version $current; now update the roles stack, then the data stack"
  exit 0
fi

[[ -n $current ]] || { echo "the service stack pins no RouterKeyVersion; run with --migrate; stop" >&2; exit 1; }
keep "$current"
[[ -z $previous ]] || keep "$previous"

if [[ -n $previous ]]; then
  aws_ cloudfront wait distribution-deployed --id "$distribution"
  done_with=$previous
  update "$current" "$previous" "" "$current" ""
  release "$done_with"
  echo "finished the change to version $current; run again for a new key"
  exit 0
fi

old=$current
if [[ $mode == to ]]; then
  [[ $target != "$old" ]] || { echo "the stack already names $target; stop" >&2; exit 1; }
  key_of "$secret" --version-id "$target"
  next=$target
  keep "$next"
else
  python3 -I -c 'import json, secrets
open("router-key.json", "x").write(json.dumps({"key": secrets.token_hex(32)}))'
  # A new version of the secret, with its label, which the router reads
  # only once the stack names it.
  next=$(python3 -I -c 'import uuid; print(uuid.uuid4())')
  aws_ secretsmanager put-secret-value --secret-id "$secret" --secret-string file://router-key.json \
    --client-request-token "$next" --version-stages "$(label_of "$next")" --output text --query VersionId >/dev/null
fi
origin=$(origin_header)
update "$old" "" "" "$next" "$old" "$origin"
aws_ cloudfront wait distribution-deployed --id "$distribution"
update "$next" "$old" "" "$next" ""
release "$old"
echo "now on version $next, from version $old"
