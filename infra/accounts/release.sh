#!/usr/bin/env bash
# Build the accounts release, verify a candidate task image, or execute its reviewed change set.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
case "${1:-}/$#" in
  build/2|verify/3|apply/4|apply-ingress/5) ;;
  *) fail 'Usage: release.sh build SHA | verify SHA DIGEST | apply SHA DIGEST CHANGE_SET_ARN | apply-ingress TEMPLATE_SHA IMAGE_SHA DIGEST CHANGE_SET_ARN' ;;
esac
action=$1
revision=$2
image_revision=$revision
digest=${3:-}
if [[ "$action" == apply-ingress ]]; then
  image_revision=$3
  digest=$4
  [[ "$image_revision" =~ ^[0-9a-f]{40}$ ]] || fail 'Use the full lowercase image commit SHA.'
fi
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
if [[ "$action" == apply-ingress ]]; then
  git --no-replace-objects rev-list --first-parent "$revision" | grep -Fx "$image_revision" >/dev/null ||
    fail 'The image commit must be on the first-parent history of the reviewed main template.'
  python3 -I scripts/require_main_ci.py "$image_revision" >&2
fi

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
  --image-ids "imageTag=$image_revision" --query 'imageDetails[0].imageDigest' --output text)
[[ "$digest" == "$published" ]] || fail 'The immutable ECR commit tag and candidate digest differ.'
image="$repository@$digest"
docker pull --platform linux/arm64 "$image" >&2
identity=$(docker image inspect --format '{{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")
[[ "$identity" == "linux/arm64 $image_revision" ]] || fail 'Image platform or revision label differs from the release.'

# Refuse ingress changes during a rollout or with a different deployed task image.
verify_web_image() {
  local containers=$1 task
  task=$("${aws_cmd[@]}" ecs describe-services --cluster "$stack" --services leverage-accounts-web --output json |
    jq -er '
      select(.failures == [] and (.services | length) == 1) | .services[0] |
      select(.serviceName == "leverage-accounts-web" and .status == "ACTIVE" and
             .desiredCount > 0 and .runningCount == .desiredCount and .pendingCount == 0 and
             (.deployments | length) == 1 and .deployments[0].status == "PRIMARY" and
             .deployments[0].rolloutState == "COMPLETED" and .deployments[0].taskDefinition == .taskDefinition) |
      .taskDefinition | strings | select(length > 0)'
  ) || fail 'The production web service is missing or its deployment is unstable.'
  "${aws_cmd[@]}" ecs describe-task-definition --task-definition "$task" --output json |
    jq -e --argjson expected "$containers" '
      [.taskDefinition.containerDefinitions[] | {name, image}] | sort_by(.name) == ($expected | sort_by(.name))' >/dev/null ||
    fail 'The deployed web task differs from the verified image.'
}

# Compare both AWS responses in memory. Never log parameter values.
verify_ingress() {
  local current containers proof=''
  if jq -e 'any(.Changes[]; .ResourceChange.LogicalResourceId == "WebTasksAlarm")' <<<"$details" >/dev/null; then
    # The property-level view excludes dependencies with no actual change.
    # Discard property values before passing the evidence to the validator.
    proof=$("${change_set[@]}" describe-change-set "${target[@]}" --include-property-values --output json |
      jq -ec '{ChangeSetId, StackId, Status, ExecutionStatus, NextToken,
        Changes: [.Changes[] | {Type, ResourceChange: (.ResourceChange |
          {LogicalResourceId, ResourceType, Action, Replacement})}]}')
  fi
  current=$("${change_set[@]}" describe-stacks --stack-name "$stack" --output json)
  containers=$(python3 -I - "$stack" "$digest" "$image" 3<<<"$current" 4<<<"$details" \
    6<<<"$proof" 5< <(git --no-replace-objects show "$revision:infra/accounts/service.yaml") <<'PYTHON'
import json
import os
import re
import sys

def require(condition, message):
    if not condition:
        sys.exit(message)

def parameters(items, previous):
    values = {}
    for param in items:
        key = param["ParameterKey"]
        require(key not in values, "Duplicate parameter.")
        if param.get("UsePreviousValue") is True:
            require(key in previous, "Previous parameter is missing.")
            value = previous[key]
            require(param.get("ParameterValue", value) == value, "Conflicting parameter value.")
        else:
            value = param["ParameterValue"]
            require(isinstance(value, str) and value != "****", "Unverifiable parameter value.")
        values[key] = value
    return values

def verify_alarm_dependency(change, candidate):
    expected = {"Target": {"Attribute": "Properties", "Name": "Dimensions", "RequiresRecreation": "Never"},
                "Evaluation": "Dynamic", "ChangeSource": "ResourceAttribute", "CausingEntity": "WebService.Name"}
    require(change["ResourceType"] == "AWS::CloudWatch::Alarm" and change["Replacement"] == "False"
            and change["PhysicalResourceId"] == "leverage-accounts-web-not-running"
            and change["Scope"] == ["Properties"] and change["Details"] == [expected],
            "Unexpected web task alarm change.")
    with os.fdopen(6) as stream:
        proof = json.load(stream)
    require(all(proof[key] == candidate[key] for key in ("ChangeSetId", "StackId", "Status", "ExecutionStatus"))
            and not proof.get("NextToken"), "Incomplete property comparison or wrong change set.")

    def actions(plan):
        return sorted((item["Type"], c["LogicalResourceId"], c["ResourceType"], c["Action"], c.get("Replacement"))
                      for item in plan["Changes"] for c in [item["ResourceChange"]])

    planned = actions(candidate)
    planned.remove(("Resource", "WebTasksAlarm", "AWS::CloudWatch::Alarm", "Modify", "False"))
    require(("Resource", "WebService", "AWS::ECS::Service", "Modify", "False") in planned
            and actions(proof) == planned, "Expected only a web service dependency with no alarm edit.")

def validate():
    with os.fdopen(3) as stream:
        stack, = json.load(stream)["Stacks"]
    with os.fdopen(4) as stream:
        candidate = json.load(stream)
    stack_name, digest, image = sys.argv[1:]
    require(stack["StackName"] == stack_name and stack["StackId"] == candidate["StackId"]
            and stack["StackId"].startswith(f"arn:aws:cloudformation:us-east-1:138035228493:stack/{stack_name}/")
            and stack["StackStatus"] in ("CREATE_COMPLETE", "UPDATE_COMPLETE", "UPDATE_ROLLBACK_COMPLETE")
            and candidate["Status"] == "CREATE_COMPLETE" and candidate["ExecutionStatus"] == "AVAILABLE"
            and not candidate.get("NextToken"), "Change set is incomplete or targets a different stack.")
    before = parameters(stack["Parameters"], {})
    after = parameters(candidate["Parameters"], before)
    phases = ["alb", "dual", "gateway", "detached", "retired"]
    old, new = before.pop("IngressPhase", "alb"), after.pop("IngressPhase")
    require(old != "retired" and abs(phases.index(old) - phases.index(new)) == 1,
            "IngressPhase must move one step from a recoverable phase.")
    require(before == after and before["ImageDigest"] == digest, "Non-ingress parameters or live digest differ.")
    require(before.get("YcNetworkMode", "awake") == "awake" and before["DesiredCount"] == "1",
            "Ingress rollout needs the network awake and the service running.")

    edge = {
        "EdgeGroup": "AWS::EC2::SecurityGroup", "EdgeToTasks": "AWS::EC2::SecurityGroupIngress",
        "Edge": "AWS::ElasticLoadBalancingV2::LoadBalancer", "Target": "AWS::ElasticLoadBalancingV2::TargetGroup",
        "Https": "AWS::ElasticLoadBalancingV2::Listener", "Http": "AWS::ElasticLoadBalancingV2::Listener",
        "HostRule": "AWS::ElasticLoadBalancingV2::ListenerRule",
        "TargetErrorsAlarm": "AWS::CloudWatch::Alarm", "EdgeErrorsAlarm": "AWS::CloudWatch::Alarm",
    }
    dns_switch = {old, new} == {"dual", "gateway"}
    require(bool(candidate["Changes"]), "No resource changes to review.")
    for item in candidate["Changes"]:
        change = item["ResourceChange"]
        logical, kind = change["LogicalResourceId"], change["ResourceType"]
        require(item["Type"] == "Resource" and not change.get("ChangeSetId"), "Unexpected nested change.")
        # Once drained, an empty target group is intentional. The new external
        # health alarm is already active and follows the production alias.
        if logical == "NoHealthyTargetAlarm":
            require(kind == "AWS::CloudWatch::Alarm" and (old, new, change["Action"]) in {
                ("gateway", "detached", "Remove"), ("detached", "gateway", "Add")
            }, "Unexpected target health alarm change.")
        elif change["Action"] == "Remove":
            require(new == "retired" and edge.get(logical) == kind, "Unexpected resource removal.")
        else:
            require(change["Action"] == "Modify", "Unexpected resource action.")
            if logical == "WebTask":
                require(kind == "AWS::ECS::TaskDefinition" and change["Replacement"] in ("True", "False", "Conditional"),
                        "Unexpected task definition change.")
            elif logical == "WebTasksAlarm":
                verify_alarm_dependency(change, candidate)
            elif logical == "WebService":
                require(kind == "AWS::ECS::Service" and change["Replacement"] == "False",
                        "The web service must update in place.")
            else:
                require(logical == "Alias" and kind == "AWS::Route53::RecordSet" and
                        change["Replacement"] == "False" and dns_switch, "Unexpected resource or DNS change.")

    # Read the adapter pin from the reviewed WebTask only. A change to this
    # template layout requires updating the verifier alongside the template.
    with os.fdopen(5) as stream:
        template = stream.read()
    task = re.search(r"^  WebTask:\n(.*?)(?=^  [A-Za-z0-9]+:|\Z)", template, re.M | re.S)
    require(task, "Missing reviewed web task definition.")
    adapter, = re.findall(r"^          - Name: adapter\n"
                          r"            Image: (nginx:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}"
                          r"@sha256:[0-9a-f]{64})$", task[1], re.M)
    expected = [{"name": "web", "image": image}]
    if old != "alb":
        expected.append({"name": "adapter", "image": adapter})
    return expected

try:
    print(json.dumps(validate()))
except (KeyError, TypeError, ValueError):
    sys.exit("Missing or invalid stack or change set evidence.")
PYTHON
  )
  verify_web_image "$containers"
}

case "$action" in
  build) echo "$digest" ;;
  verify) echo "$image" ;;
  apply|apply-ingress)
    arn=${5:-$4}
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
    if [[ "$action" == apply-ingress ]]; then
      verify_ingress
    else
      # An ordinary image release must not reset either network control.
      controls=$("${change_set[@]}" describe-stacks --stack-name "$stack" --output json |
        jq -ec 'select((.Stacks | length) == 1) | .Stacks[0] |
          [.Parameters[]? | select(.ParameterKey == "IngressPhase" or .ParameterKey == "YcNetworkMode")]')
      jq -e --argjson live "$controls" '
        def unchanged($key; $default):
          [$live[] | select(.ParameterKey == $key)] as $old |
          [.Parameters[] | select(.ParameterKey == $key)] as $new |
          ($old[0].ParameterValue // $default) as $current |
          ($old | length) <= 1 and
          (if ($new | length) == 0 then $current == $default
           else ($new | length) == 1 and
             ($new[0].ParameterValue == $current or
              ($new[0].UsePreviousValue == true and $new[0].ParameterValue == null))
           end);
        unchanged("IngressPhase"; "alb") and unchanged("YcNetworkMode"; "awake")
      ' <<<"$details" >/dev/null || fail 'An image release must preserve IngressPhase and YcNetworkMode.'
    fi
    "${change_set[@]}" execute-change-set "${target[@]}"
    ;;
esac
