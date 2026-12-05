#!/usr/bin/env bash
# Build the accounts release, verify a candidate task image, or execute its reviewed change set.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
case "${1:-}/$#" in
  build/2|verify/3|apply/4) ;;
  *) fail 'Usage: release.sh build SHA | verify SHA DIGEST | apply SHA DIGEST CHANGE_SET_ARN' ;;
esac
action=$1
revision=$2
digest=${3:-}
[[ "$revision" =~ ^[0-9a-f]{40}$ ]] || fail 'Use the full lowercase Git commit SHA.'
if [[ "$action" != build ]]; then
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail 'Use the immutable sha256 digest from the build.'
fi

cd "$(dirname "$0")/../.."
head=$(git --no-replace-objects rev-parse --verify HEAD)
[[ "$head" == "$revision" ]] || fail 'Check out the exact release commit.'
status=$(git status --porcelain --untracked-files=all)
[[ -z "$status" ]] || fail 'The release checkout has uncommitted files.'
python3 -I scripts/require_main_ci.py "$revision" >&2

: "${AWS_PROFILE:?Set the authorized AWS CLI profile}"
aws_cmd=(aws --profile "$AWS_PROFILE" --region us-east-1)
account=138035228493
stack=leverage-accounts-production
repository="$account.dkr.ecr.us-east-1.amazonaws.com/$stack"
caller=$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)
[[ "$caller" == "$account" ]] || fail 'Unexpected AWS account.'
mutability=$("${aws_cmd[@]}" ecr describe-repositories --repository-names "$stack" \
  --query 'repositories[0].imageTagMutability' --output text)
[[ "$mutability" == IMMUTABLE ]] || fail 'The accounts release repository must use immutable tags.'

if [[ "$action" == build ]]; then
  metadata=$(mktemp)
  trap 'rm -f "$metadata"' EXIT
  git --no-replace-objects archive --format=tar "$revision:accounts" |
    docker buildx build --pull --no-cache-filter base --platform linux/arm64 \
      --label "org.opencontainers.image.revision=$revision" --tag "$repository:$revision" \
      --metadata-file "$metadata" --push - >&2
  digest=$(jq -er '."containerimage.digest" | select(test("^sha256:[0-9a-f]{64}$"))' "$metadata")
fi
published=$("${aws_cmd[@]}" ecr describe-images --repository-name "$stack" \
  --image-ids "imageTag=$revision" --query 'imageDetails[0].imageDigest' --output text)
[[ "$digest" == "$published" ]] || fail 'The immutable ECR commit tag and candidate digest differ.'
image="$repository@$digest"
docker pull --platform linux/arm64 "$image" >&2
identity=$(docker image inspect --format '{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")
[[ "$identity" == "linux/arm64 $revision" ]] || fail 'Image platform or revision label differs from the release.'

case "$action" in
  build) echo "$digest" ;;
  verify) echo "$image" ;;
  apply)
    arn=$4
    change_set=("${aws_cmd[@]}" cloudformation)
    target=(--stack-name "$stack" --change-set-name "$arn")
    details=$("${change_set[@]}" describe-change-set "${target[@]}" --output json)
    jq -e --arg arn "$arn" --arg stack "$stack" --arg digest "$digest" '
      .ChangeSetId == $arn and .StackName == $stack and
      ([.Parameters[] | select(.ParameterKey == "ImageDigest") | .ParameterValue] == [$digest])
    ' <<<"$details" >/dev/null || fail 'Change set ARN, stack or ImageDigest differs from the release.'
    template_blob=$("${change_set[@]}" get-template "${target[@]}" --template-stage Original --output json |
      jq -ej '.TemplateBody | strings' | git hash-object --stdin)
    expected_blob=$(git --no-replace-objects rev-parse "$revision:infra/accounts/service.yaml")
    [[ "$template_blob" == "$expected_blob" ]] || fail 'The change set service template differs from the release commit.'
    "${change_set[@]}" execute-change-set "${target[@]}"
    ;;
esac
