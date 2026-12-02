#!/usr/bin/env bash
# Read only. Monthly receipt check (ADR 0030, Receipts): compare the
# successful kms:Sign calls on the receipt keys over the last 30 days with
# the deploys that succeeded in the same window, and fail if they differ.
set -euo pipefail
: "${AWS_PROFILE:?Set the authorized AWS CLI profile}"
: "${APPS_ACCOUNT_ID:?Set APPS_ACCOUNT_ID to the apps account ID}"
aws_cmd=(aws --profile "$AWS_PROFILE" --region us-east-1 --output json)
[[ "$("${aws_cmd[@]}" sts get-caller-identity --query Account --output text)" == "$APPS_ACCOUNT_ID" ]]

# CloudTrail's event history lags by up to about 15 minutes, so the window
# ends an hour ago on both sides.
iso() { date -u -v"$1" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -d "$2" +%Y-%m-%dT%H:%M:%S.000Z; }
since=$(iso -30d '30 days ago')
until=$(iso -1H '1 hour ago')
echo "Window: $since to $until"

key_arns=$("${aws_cmd[@]}" kms list-aliases \
  --query "Aliases[?starts_with(AliasName, 'alias/leverage-hosting-receipt-')].TargetKeyId" --output text | tr '\t' '\n')
[[ -n "$key_arns" ]] || { echo 'No receipt key alias found.' >&2; exit 1; }

signatures=0
while read -r key_id; do
  key_arn=$("${aws_cmd[@]}" kms describe-key --key-id "$key_id" --query KeyMetadata.Arn --output text)
  events=$("${aws_cmd[@]}" cloudtrail lookup-events \
    --lookup-attributes "AttributeKey=ResourceName,AttributeValue=$key_arn" \
    --start-time "$since" --end-time "$until" --query 'Events[]')
  count=$(jq '[.[] | select(.EventName == "Sign") | .CloudTrailEvent | fromjson
               | select(.errorCode == null)] | length' <<<"$events")
  echo "kms:Sign on $key_arn: $count"
  signatures=$((signatures + count))
done <<<"$key_arns"

# A succeeded deploy is a DEPLOY# record whose state is succeeded and whose
# receipt was signed in the window (signed_at, RFC 3339 with milliseconds).
deploys=$("${aws_cmd[@]}" dynamodb scan --table-name leverage-hosting-records --select COUNT \
  --filter-expression 'begins_with(pk, :p) AND #s = :ok AND signed_at BETWEEN :since AND :until' \
  --expression-attribute-names '{"#s":"state"}' \
  --expression-attribute-values "$(jq -nc --arg since "$since" --arg until "$until" \
    '{":p":{S:"DEPLOY#"},":ok":{S:"succeeded"},":since":{S:$since},":until":{S:$until}}')" \
  --query Count --output text)

echo "Signatures: $signatures"
echo "Succeeded deploys: $deploys"
if [[ "$signatures" != "$deploys" ]]; then
  echo 'The counts differ: find the signatures no deploy accounts for in CloudTrail before anything else.' >&2
  exit 1
fi
echo 'Every signature matches a deploy.'
