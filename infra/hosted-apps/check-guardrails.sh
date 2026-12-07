#!/usr/bin/env bash
# Read only. Check the apps account's walls: network, security groups, DNS
# firewall, cluster settings, receipt keys and the app execution role.
set -euo pipefail
: "${AWS_PROFILE:?Set the authorized AWS CLI profile}"
: "${APPS_ACCOUNT_ID:?Set APPS_ACCOUNT_ID to the apps account ID}"
aws_cmd=(aws --profile "$AWS_PROFILE" --region us-east-1 --output json)
# A failed call is never an empty answer. A plain `var=$(aws ...)` stops the
# script (set -e); a `$(aws ...)` inside an argument, a function run in a
# `$(...)` or a process substitution does not, so every such call is either
# captured first by a plain assignment or caught by `check`, which fails on
# an empty answer, and by the explicit `|| return 1` in role_documents.
caller=$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)
[[ "$caller" == "$APPS_ACCOUNT_ID" ]] || { printf 'FAIL  the profile is not the apps account\n' >&2; exit 1; }

# check <label> <jq filter> <json>: print the label, fail unless the filter holds.
check() {
  if [[ -z "$3" ]]; then
    printf 'FAIL  %s (the call it reads failed or answered nothing)\n' "$1" >&2
    exit 1
  fi
  if jq -e "$2" <<<"$3" >/dev/null; then
    printf 'ok    %s\n' "$1"
  else
    printf 'FAIL  %s\n' "$1" >&2
    jq . <<<"$3" >&2
    exit 1
  fi
}
stack_output() {
  "${aws_cmd[@]}" cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text
}

vpc=$(stack_output leverage-hosting-network VpcId)
apps_group=$(stack_output leverage-hosting-network AppsSecurityGroupId)
db_group=$(stack_output leverage-hosting-network DbSecurityGroupId)
rule_group=$(stack_output leverage-hosting-network DnsRuleGroupId)

# Network: no way out of the apps VPC.
check 'no internet gateway on the apps VPC' 'length == 0' \
  "$("${aws_cmd[@]}" ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$vpc" --query InternetGateways)"
eigw=$("${aws_cmd[@]}" ec2 describe-egress-only-internet-gateways --query EgressOnlyInternetGateways)
check 'no egress-only internet gateway on the apps VPC' "[.[] | select(any(.Attachments[]?; .VpcId == \"$vpc\"))] | length == 0" "$eigw"
nat=$("${aws_cmd[@]}" ec2 describe-nat-gateways --query NatGateways)
check 'no NAT gateway in the apps VPC' "[.[] | select(.VpcId == \"$vpc\" and .State != \"deleted\")] | length == 0" "$nat"
check 'no VPC endpoint in the apps VPC' 'length == 0' \
  "$("${aws_cmd[@]}" ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$vpc" --query VpcEndpoints)"
check 'every route in the apps VPC is the local route' \
  'length > 0 and all(.[]; all(.Routes[]; .GatewayId == "local"))' \
  "$("${aws_cmd[@]}" ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc" --query RouteTables)"
check 'no default VPC in us-east-1' 'length == 0' \
  "$("${aws_cmd[@]}" ec2 describe-vpcs --filters Name=is-default,Values=true --query Vpcs)"

# Security groups.
groups=$("${aws_cmd[@]}" ec2 describe-security-groups --group-ids "$apps_group" "$db_group" --query SecurityGroups)
check 'apps: no ingress, only TCP 5432 out to db' "
  (.[] | select(.GroupId == \"$apps_group\")) as \$g
  | (\$g.IpPermissions | length) == 0
  and (\$g.IpPermissionsEgress | length) == 1
  and (\$g.IpPermissionsEgress[0] | .IpProtocol == \"tcp\" and .FromPort == 5432 and .ToPort == 5432
       and (.IpRanges | length) == 0 and (.Ipv6Ranges | length) == 0 and (.PrefixListIds | length) == 0
       and ([.UserIdGroupPairs[].GroupId] == [\"$db_group\"]))" "$groups"
check 'db: only TCP 5432 in from apps, out to 127.0.0.1/32 only' "
  (.[] | select(.GroupId == \"$db_group\")) as \$g
  | (\$g.IpPermissions | length) == 1
  and (\$g.IpPermissions[0] | .IpProtocol == \"tcp\" and .FromPort == 5432 and .ToPort == 5432
       and (.IpRanges | length) == 0 and (.Ipv6Ranges | length) == 0
       and ([.UserIdGroupPairs[].GroupId] == [\"$apps_group\"]))
  and (\$g.IpPermissionsEgress | length) == 1
  and ([\$g.IpPermissionsEgress[0].IpRanges[].CidrIp] == [\"127.0.0.1/32\"])
  and (\$g.IpPermissionsEgress[0].UserIdGroupPairs | length) == 0" "$groups"

# DNS Firewall.
check 'DNS firewall rule group associated with the apps VPC' \
  "[.[] | select(.VpcId == \"$vpc\" and .FirewallRuleGroupId == \"$rule_group\" and .Status == \"COMPLETE\")] | length == 1" \
  "$("${aws_cmd[@]}" route53resolver list-firewall-rule-group-associations --vpc-id "$vpc" --query FirewallRuleGroupAssociations)"
check 'DNS firewall fails closed' '.FirewallFailOpen == "DISABLED"' \
  "$("${aws_cmd[@]}" route53resolver get-firewall-config --resource-id "$vpc" --query FirewallConfig)"
check 'DNS firewall: one ALLOW, then BLOCK of every other name last' \
  'length == 2 and (sort_by(.Priority) | .[0].Action == "ALLOW" and .[1].Action == "BLOCK")' \
  "$("${aws_cmd[@]}" route53resolver list-firewall-rules --firewall-rule-group-id "$rule_group" --query FirewallRules)"

# The cluster.
cluster=$("${aws_cmd[@]}" rds describe-db-clusters --db-cluster-identifier leverage-hosting-apps --query 'DBClusters[0]')
check 'cluster: 0 to at most 2 ACU, pauses after 300 s' \
  '.ServerlessV2ScalingConfiguration | .MinCapacity == 0 and .MaxCapacity <= 2 and .SecondsUntilAutoPause == 300' "$cluster"
check 'cluster: Data API on, no IAM roles, encrypted, protected' \
  '.HttpEndpointEnabled == true and ((.AssociatedRoles // []) | length) == 0 and .StorageEncrypted and .DeletionProtection and .BackupRetentionPeriod >= 7' \
  "$cluster"
check 'cluster: only plpgsql, pgcrypto, citext and uuid-ossp allowed' \
  '[.[] | select(.ParameterName == "rds.allowed_extensions") | .ParameterValue] == ["plpgsql,pgcrypto,citext,uuid-ossp"]' \
  "$("${aws_cmd[@]}" rds describe-db-cluster-parameters --db-cluster-parameter-group-name leverage-hosting-apps --source user --query Parameters)"

# The cost bar, its alerts and the public functions' caps (gates 1 and 2).
# The bar is not a ceiling: live apps keep serving past it.
# The budget is the alarms stack's MonthlyBudget: the template's default,
# the owner's bar (HA-21), or the value the stack was deployed with.
monthly_budget=$("${aws_cmd[@]}" cloudformation describe-stacks --stack-name leverage-hosting-alarms \
  --query "Stacks[0].Parameters[?ParameterKey=='MonthlyBudget'].ParameterValue | [0]" --output text)
if [[ ! "$monthly_budget" =~ ^[0-9]+$ ]]; then
  printf 'FAIL  the alarms stack has no MonthlyBudget parameter (read %s)\n' "$monthly_budget" >&2
  exit 1
fi
check "the monthly cost budget is the alarms stack's MonthlyBudget, $monthly_budget USD" \
  "any(.[]; .BudgetName == \"leverage-hosting-monthly\" and .TimeUnit == \"MONTHLY\"
       and .BudgetLimit.Unit == \"USD\" and (.BudgetLimit.Amount | tonumber) == $monthly_budget)" \
  "$("${aws_cmd[@]}" budgets describe-budgets --account-id "$APPS_ACCOUNT_ID" --query 'Budgets')"
# "Stop new apps only" (HA-13): the stop budget publishes to the stop topic
# once, at all of MonthlyBudget spent. Budgets leaves ThresholdType out of
# its answer when it is the default, PERCENTAGE.
check 'the stop budget publishes once, at all of MonthlyBudget spent' \
  'length == 1 and (.[0] | .NotificationType == "ACTUAL" and .ComparisonOperator == "GREATER_THAN"
     and (.ThresholdType // "PERCENTAGE") == "PERCENTAGE" and .Threshold == 100)' \
  "$("${aws_cmd[@]}" budgets describe-notifications-for-budget --account-id "$APPS_ACCOUNT_ID" \
     --budget-name leverage-hosting-monthly --query Notifications)"
# The owner's alerts (HA-21): $100, then every $40 through $780, then $800,
# and none beyond $800, in four budgets of at most five alerts.
alerts='[]'
for n in 1 2 3 4; do
  some=$("${aws_cmd[@]}" budgets describe-notifications-for-budget --account-id "$APPS_ACCOUNT_ID" \
    --budget-name "leverage-hosting-alerts-$n" --query Notifications)
  alerts=$(jq -c --argjson some "$some" '. + $some' <<<"$alerts")
done
check "the spend alerts are the owner's 19: \$100, every \$40 through \$780, \$800" \
  'all(.[]; .NotificationType == "ACTUAL" and .ComparisonOperator == "GREATER_THAN" and .ThresholdType == "ABSOLUTE_VALUE")
   and ([.[].Threshold] | sort) == ([range(0; 18) | 100 + 40 * .] + [800])' \
  "$alerts"
# The router and the control API keep a reserved concurrency of their own
# (gate 2); the budget's stop no longer sets it to 0.
for function in leverage-hosting-router leverage-hosting-control; do
  check "$function: reserved concurrency" '.ReservedConcurrentExecutions >= 1' \
    "$("${aws_cmd[@]}" lambda get-function-concurrency --function-name "$function")"
done

# role_documents <role>: every inline policy document of the role, as one array.
# It runs inside $(...), where set -e is off: a failed call returns 1 with
# no output, and the caller's check stops on that empty answer.
role_documents() {
  local documents='[]' names name document
  names=$("${aws_cmd[@]}" iam list-role-policies --role-name "$1" --query 'PolicyNames[]' --output text) || return 1
  names=$(tr '\t' '\n' <<<"$names")
  while read -r name; do
    [[ -n "$name" ]] || continue
    document=$("${aws_cmd[@]}" iam get-role-policy --role-name "$1" --policy-name "$name" --query PolicyDocument) || return 1
    documents=$(jq -c --argjson d "$document" '. + [$d]' <<<"$documents") || return 1
  done <<<"$names"
  printf '%s\n' "$documents"
}
# roles.yaml attaches one managed policy to it, the edge writes (EdgeWrites).
# The name alone proves nothing: the attachment must be the account's own
# policy, and its default version must be exactly the template's document.
edge_arn="arn:aws:iam::$APPS_ACCOUNT_ID:policy/leverage-hosting-edge-writes"
edge_version=$("${aws_cmd[@]}" iam get-policy --policy-arn "$edge_arn" --query Policy.DefaultVersionId --output text)
edge_document=$("${aws_cmd[@]}" iam get-policy-version --policy-arn "$edge_arn" --version-id "$edge_version" \
  --query PolicyVersion.Document)
check 'control role: only the managed policy leverage-hosting-edge-writes' \
  "(.attached | length == 1 and .[0].PolicyArn == \"$edge_arn\")
   and (.document.Statement | if type == \"array\" then . else [.] end) as \$s
   | (\$s | length) > 0
   and all(\$s[]; ((keys - [\"Sid\"]) | sort) == [\"Action\", \"Effect\", \"Resource\"]
        and .Effect == \"Allow\"
        and ([.Resource | if type == \"array\" then .[] else . end] == [\"arn:aws:cloudfront::$APPS_ACCOUNT_ID:key-value-store/*\"]))
   and ([\$s[].Action | if type == \"array\" then .[] else . end] | unique | sort)
       == [\"cloudfront-keyvaluestore:DeleteKey\", \"cloudfront-keyvaluestore:DescribeKeyValueStore\",
           \"cloudfront-keyvaluestore:ListKeys\", \"cloudfront-keyvaluestore:PutKey\"]" \
  "$(jq -n \
    --argjson attached "$("${aws_cmd[@]}" iam list-attached-role-policies --role-name leverage-hosting --query AttachedPolicies)" \
    --argjson document "$edge_document" '{attached: $attached, document: $document}')"
control_documents=$(role_documents leverage-hosting)
# Decide by comparing with what roles.yaml declares, not by searching for a
# bad substring. An IAM action pattern matches a name as a glob (* and ?),
# so `hit` reads a pattern the way IAM does: "rds*" and "*" hit the Data API.
# The control role (HostingRole) declares no Data API, no secret, and an
# invoke of exactly the deploy and teardown functions; nothing is allowed by
# exclusion (NotAction, NotResource).
# shellcheck disable=SC2016  # $name, $r and $s are jq variables
glob='def arr: if type == "array" then . else [.] end;
  def hit($name): (ascii_downcase | gsub("\\."; "\\.") | gsub("\\*"; ".*") | gsub("\\?"; ".")) as $r
    | ($name | ascii_downcase | test("^" + $r + "$"));'
# shellcheck disable=SC2016
control_rule="$glob"'
  [.[].Statement | arr[] | select(.Effect == "Allow")] as $s
  | all($s[]; has("NotAction") or has("NotResource") | not)
  and all($s[]; (.Action | arr | any(hit("rds-data:ExecuteStatement") or hit("rds-data:BatchExecuteStatement")
        or hit("rds-data:BeginTransaction") or hit("rds-data:CommitTransaction")
        or hit("rds-data:RollbackTransaction") or hit("rds-data:ExecuteSql")
        or hit("secretsmanager:GetSecretValue"))) | not)
  and ([$s[] | select(.Action | arr | any(hit("lambda:InvokeFunction") or hit("lambda:InvokeAsync")
        or hit("lambda:InvokeFunctionUrl"))) | .Resource | arr[]] | unique)
      == ["arn:aws:lambda:us-east-1:ACCOUNT:function:leverage-hosting-deploy",
          "arn:aws:lambda:us-east-1:ACCOUNT:function:leverage-hosting-teardown"]'
check 'control role: no Data API, no database secret, no invoke on app functions' \
  "${control_rule//ACCOUNT/$APPS_ACCOUNT_ID}" \
  "$(jq -c --argjson d "$edge_document" '. + [$d]' <<<"$control_documents")"
# The admin API's role (AdminRole): no Data API, no secret, and an invoke of
# exactly the teardown worker, none on an app function. The teardown
# worker's role (TeardownRole): no KMS action (it signs nothing), no invoke
# and no iam:PassRole. Neither allows by exclusion.
# shellcheck disable=SC2016
admin_rule="$glob"'
  [.[].Statement | arr[] | select(.Effect == "Allow")] as $s
  | ($s | length) > 0
  and all($s[]; has("NotAction") or has("NotResource") | not)
  and all($s[]; (.Action | arr | any(hit("rds-data:ExecuteStatement") or hit("rds-data:BatchExecuteStatement")
        or hit("rds-data:BeginTransaction") or hit("rds-data:CommitTransaction")
        or hit("rds-data:RollbackTransaction") or hit("rds-data:ExecuteSql")
        or hit("secretsmanager:GetSecretValue"))) | not)
  and ([$s[] | select(.Action | arr | any(hit("lambda:InvokeFunction") or hit("lambda:InvokeAsync")
        or hit("lambda:InvokeFunctionUrl"))) | .Resource | arr[]] | unique)
      == ["arn:aws:lambda:us-east-1:ACCOUNT:function:leverage-hosting-teardown"]'
check 'admin role: no Data API, no database secret, invoke only of the teardown worker' \
  "${admin_rule//ACCOUNT/$APPS_ACCOUNT_ID}" "$(role_documents leverage-hosting-admin)"
# shellcheck disable=SC2016
teardown_rule="$glob"'
  [.[].Statement | arr[] | select(.Effect == "Allow")] as $s
  | ($s | length) > 0
  and all($s[]; has("NotAction") or has("NotResource") | not)
  and all($s[]; (.Action | arr | any(ascii_downcase | startswith("kms:"))) | not)
  and all($s[]; (.Action | arr | any(hit("kms:Sign") or hit("kms:Verify") or hit("kms:GetPublicKey") or hit("kms:Decrypt")
        or hit("lambda:InvokeFunction") or hit("lambda:InvokeAsync") or hit("lambda:InvokeFunctionUrl")
        or hit("iam:PassRole"))) | not)'
check 'teardown role: no kms action, no invoke, no iam:PassRole' \
  "$teardown_rule" "$(role_documents leverage-hosting-teardown)"
# Both roles carry exactly one managed policy, the edge writes (EdgeWrites),
# the account's own as for the control role.
for role in leverage-hosting-admin leverage-hosting-teardown; do
  check "$role: only the managed policy leverage-hosting-edge-writes" \
    ". | length == 1 and .[0].PolicyArn == \"$edge_arn\"" \
    "$("${aws_cmd[@]}" iam list-attached-role-policies --role-name "$role" --query AttachedPolicies)"
done
# Each function runs as the role made for it (service.yaml): a role of its
# own is no use if the function still runs as another.
for pair in leverage-hosting-admin:leverage-hosting-admin leverage-hosting-teardown:leverage-hosting-teardown; do
  check "${pair%%:*}: runs as role ${pair##*:}" \
    ". == \"arn:aws:iam::$APPS_ACCOUNT_ID:role/${pair##*:}\"" \
    "$("${aws_cmd[@]}" lambda get-function-configuration --function-name "${pair%%:*}" --query Role)"
done
# roles.yaml's SiteUnpackRole: each action on exactly its own resource, as
# "action resource" pairs, and nothing allowed by exclusion.
# shellcheck disable=SC2016
unpack_rule="$glob"'
  [.[].Statement | arr[] | select(.Effect == "Allow")] as $s
  | all($s[]; has("NotAction") or has("NotResource") | not)
  and ([$s[] | (.Action | arr[]) as $a | (.Resource | arr[]) as $r | "\($a) \($r)"] | unique)
      == ["ecr:BatchGetImage arn:aws:ecr:us-east-1:ACCOUNT:repository/apps/*",
          "ecr:GetDownloadUrlForLayer arn:aws:ecr:us-east-1:ACCOUNT:repository/apps/*",
          "logs:CreateLogStream arn:aws:logs:us-east-1:ACCOUNT:log-group:/aws/lambda/leverage-hosting-site-unpack:log-stream:*",
          "logs:PutLogEvents arn:aws:logs:us-east-1:ACCOUNT:log-group:/aws/lambda/leverage-hosting-site-unpack:log-stream:*",
          "s3:PutObject arn:aws:s3:::leverage-hosting-sites-ACCOUNT/sites/*"]'
check 'site unpacker role: only ECR reads and site writes' \
  "${unpack_rule//ACCOUNT/$APPS_ACCOUNT_ID}" \
  "$(role_documents leverage-hosting-site-unpack)"

# Receipt keys: every receipt key stack exports LeverageHostingReceiptKeyNArn.
receipt_keys=$("${aws_cmd[@]}" cloudformation list-exports --query Exports |
  jq -c '[.[] | select(.Name | test("^LeverageHostingReceiptKey[0-9]+Arn$"))
          | {number: (.Name | capture("(?<n>[0-9]+)").n), arn: .Value}]')
check 'at least one receipt key export' 'length >= 1' "$receipt_keys"
aliases=$("${aws_cmd[@]}" kms list-aliases --query "Aliases[?starts_with(AliasName, 'alias/leverage-hosting-receipt-')]")
receipt_lines=$(jq -r '.[] | "\(.number) \(.arn)"' <<<"$receipt_keys")
while read -r number key_arn; do
  check "receipt key $number: P-256, sign and verify, enabled" \
    '.KeySpec == "ECC_NIST_P256" and .KeyUsage == "SIGN_VERIFY" and .KeyState == "Enabled"' \
    "$("${aws_cmd[@]}" kms describe-key --key-id "$key_arn" --query KeyMetadata)"
  check "receipt key $number: kms:Sign denied to all but the deploy role" \
    "any(.Statement[]; .Effect == \"Deny\" and .Action == \"kms:Sign\"
         and .Condition.ArnNotEquals[\"aws:PrincipalArn\"] == \"arn:aws:iam::$APPS_ACCOUNT_ID:role/leverage-hosting-deploy\")" \
    "$("${aws_cmd[@]}" kms get-key-policy --key-id "$key_arn" --policy-name default --query Policy --output text)"
  # The permission guard keeps a receipt key by this tag.
  check "receipt key $number: tagged leverage:key-id hosting-p256-$number" \
    "any(.[]; .TagKey == \"leverage:key-id\" and .TagValue == \"hosting-p256-$number\")" \
    "$("${aws_cmd[@]}" kms list-resource-tags --key-id "$key_arn" --query Tags)"
  check "receipt key $number: alias/leverage-hosting-receipt-$number names it" \
    "any(.[]; .AliasName == \"alias/leverage-hosting-receipt-$number\" and .TargetKeyId as \$t | \"$key_arn\" | endswith(\"/\" + \$t))" \
    "$aliases"
done <<<"$receipt_lines"

# The app execution role.
check 'app role: no managed policies' 'length == 0' \
  "$("${aws_cmd[@]}" iam list-attached-role-policies --role-name leverage-hosting-app --query AttachedPolicies)"
documents=$(role_documents leverage-hosting-app)
# roles.yaml's AppExecutionRole allows the six network interface actions on
# "*" and nothing else, no logs actions among them.
# shellcheck disable=SC2016
check 'app role: only the network interface actions' \
  "$glob"'
  [.[].Statement | arr[] | select(.Effect == "Allow")] as $s
  | all($s[]; has("NotAction") or has("NotResource") | not)
  and ([$s[].Action | arr[]] | unique)
      == ["ec2:AssignPrivateIpAddresses", "ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface",
          "ec2:DescribeNetworkInterfaces", "ec2:DescribeSubnets", "ec2:UnassignPrivateIpAddresses"]
  and ([$s[].Resource | arr[]] | unique) == ["*"]' "$documents"
check 'app role: everything denied when lambda:SourceFunctionArn is present' \
  'any(.[].Statement[]; .Effect == "Deny" and .Action == "*" and .Resource == "*"
       and .Condition.Null["lambda:SourceFunctionArn"] == "false")' "$documents"
echo 'Every guardrail holds.'
