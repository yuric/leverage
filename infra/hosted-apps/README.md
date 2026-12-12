# Hosted apps infrastructure

These templates and checks make the AWS side of
[Hosted apps](../../docs/hosted-apps/PRD.md): a new AWS Organization
managed from the shared account, its apps member account,
and in it the network, database, keys, data and the hosting service, as
[ADR 0030](../../docs/adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
and [its amendment of 2026-12-02][amendment] decide. The hosting
service's HTTP interface is in
[the hosting API](../../docs/hosted-apps/hosting-api.md).

## Provisioning order

Everything runs in us-east-1. Select the AWS CLI profile explicitly and
check `aws sts get-caller-identity` before each deployment. Review every
change with a change set. The operator needs AWS CLI v2, Bash, jq and
Python 3.

| Stack | Template | Account | Responsibility |
| --- | --- | --- | --- |
| `leverage-hosting-organization` | [Organization](organization.yaml) | Management (the shared account) | The apps member account and the service control policies at the root and on it (HA-25). |
| `leverage-hosting-roles` | [Roles](roles.yaml) | Apps | An IAM administrator creates the app execution role, the router, control (`leverage-hosting`), admin, jobs, deploy, teardown, site unpacker and push roles, and one role per schedule. |
| `leverage-hosting-network` | [Network](network.yaml) | Apps | The VPC, two private subnets with only the local route, the `apps` and `db` security groups and the DNS Firewall. |
| `leverage-hosting-data` | [Data](data.yaml) | Apps | The names, records and figures tables, the static sites bucket, the router's log group and the router's key. |
| `leverage-hosting-database` | [Database](database.yaml) | Apps | The shared Aurora PostgreSQL Serverless v2 cluster, at most 2 ACU, its parameter group and its administrator secret. |
| `leverage-hosting-receipt-key-N` | [Receipt key](receipt-key.yaml) | Apps | One P-256 receipt key per stack, `hosting-p256-N`. |
| `leverage-hosting-service` | [Service](service.yaml) | Apps | The hosting functions, their function URLs and schedules, CloudFront and the optional DNS alias. |
| `leverage-hosting-alarms` | [Alarms](alarms.yaml) | Apps | The stop budget at the $800 bar, the 19 spend alerts and their topic, the alarm topic, the key both are encrypted with, and the alarms. |

Stacks in the apps account read each other through exports named
`LeverageHosting…`. Role, table, bucket, secret and cluster names are
fixed, so the roles stack can name them before they exist.

1. Create the Organization in the shared account, which
   becomes its management account ([ADR 0030's amendment][amendment]).
   The owner chose to do this, and to deploy the organization stack, as
   that account's root user. Service control policies never apply to the
   management account, so it runs no Hosted apps workload: every stack
   below except the organization stack goes in the apps account. The
   account service and the other projects already in the shared account
   stay outside the guards, as today, and their stacks do not change. As
   the shared account's root user:

   ```sh
   aws organizations create-organization --feature-set ALL
   root_id=$(aws organizations list-roots --query 'Roots[0].Id' --output text)
   aws organizations enable-policy-type --root-id "$root_id" \
     --policy-type SERVICE_CONTROL_POLICY
   ```

2. Deploy the organization stack with `RootId`, `AppsAccountEmail`,
   `AttachRegionGuard=false` and the four network parameters left empty.
   It creates the apps account, whose `OrganizationAccountAccessRole` the
   management account's IAM principals can assume, and attaches the root
   guard and the permission guard. The region guard is made but not
   attached yet: it would deny the next step's deletions outside
   us-east-1. Record the `AppsAccountId` output; the checks read it as
   `APPS_ACCOUNT_ID`.
3. In the apps account, as an IAM administrator, create two roles by hand.
   The root user cannot assume a role, so this step needs an IAM principal
   (not rechecked against AWS's pages for this change). The roles are the
   infrastructure role (`InfraRoleName`, default
   `leverage-hosting-infra`), the CloudFormation service role every apps
   account stack is deployed with (`--role-arn`), and the break-glass role
   (`BreakGlassRoleName`, default `leverage-hosting-break-glass`), trusted
   only by the management account's administrators with MFA and otherwise
   never used; in the shared account those are all its administrators,
   the other projects' included. Delete the default VPC, with its subnets and internet
   gateway, in every Region the account has. Then update the organization
   stack with `AttachRegionGuard=true`, which attaches the region guard;
   its `RegionGuard` output says `attached`. A default VPC found after
   this can only be deleted outside us-east-1 with the break-glass role.
4. Request, through Service Quotas in the apps account, Lambda's
   Concurrent executions in us-east-1 raised to about 2,200: each app
   reserves 2, and 100 must stay unreserved (ADR 0030, Database;
   question 2 of the PRD). The router and the control API reserve their
   own, the service stack's `RouterConcurrency` (50) and
   `ControlConcurrency` (10); the other hosting functions share what is
   left unreserved. The service stack cannot be made until the quota
   leaves room for both reservations and the 100 unreserved. The quota
   granted caps the number of web apps: see
   [Web app places](#web-app-places). Record the granted figure; the
   service stack's and the alarms stack's `ConcurrencyQuota` take it.
5. For now the apps domain is `ageoflever.com`, by the owner's decision of
   2026-12-03: apps live at `<name>.ageoflever.com`, and no domain is
   bought or submitted to the Public Suffix List, which is deferred, not
   ruled out. The cookie and safe-browsing risks of that are accepted for
   launch (question 39; [ADR 0030's second amendment][amendment-domain]).
   Request a DNS-validated ACM certificate for `*.ageoflever.com` in us-east-1. Where its hosted zone and the
   records already in that domain are managed is not decided here: settle
   it before this step, so that no existing record is overwritten. List
   the names already in the live `ageoflever.com` zone: an app name is the
   short name, a hyphen and four letters and digits, and the hosting
   service knows only HA-26's reserved names, so a record whose name has
   that form must be removed, or the name added to
   `Hosting::Ids::RESERVED_NAMES` (`hosting/lib/hosting/ids.rb`), before
   the first app.
6. Have the IAM administrator deploy the roles stack with
   `ReceiptKeyArns` empty.
7. Deploy the network stack with `ClusterNames` at its placeholder, then
   the data stack, then the database stack with `EngineVersion` set to an
   Aurora PostgreSQL release of 17.4 or later that offers auto-pause and
   the Data API in us-east-1. Enable termination protection on the data
   and database stacks.
8. Update the network stack with `ClusterNames` set to the database
   stack's `ClusterEndpoint` and `WriterEndpoint` outputs. See
   [The DNS Firewall's names](#the-dns-firewalls-names). Then run
   `infra/hosted-apps/attach-placement-guard.sh`
   ([Operator checks](#operator-checks)), which updates the organization
   stack with `AppsVpcId`, `AppsSubnetAId`, `AppsSubnetBId` and
   `AppsSecurityGroupId` read from the network stack's `VpcId`,
   `SubnetAId`, `SubnetBId` and `AppsSecurityGroupId` outputs. Do not type
   the four IDs: the organization stack cannot read the network stack, in
   another account, so its rules refuse one ID without the others and the
   same subnet twice, but not a well-formed ID that is not the network's,
   and a guard made with one refuses every app function the deploy worker
   creates. This
   attaches the placement guard before any app function can exist; its
   `PlacementGuard` output then names the policy instead of "not yet".
9. Deploy `leverage-hosting-receipt-key-1` with `KeyNumber=1`,
   `KeyStatus=current`, and `leverage-hosting-receipt-key-2` with
   `KeyNumber=2`, `KeyStatus=next`. Then have the IAM administrator update
   the roles stack with both `KeyArn` outputs in `ReceiptKeyArns`. Once a
   key is made, its policy can be changed only with the break-glass role:
   the permission guard's `KeepReceiptKeys` statement denies
   `kms:PutKeyPolicy` on every key tagged `leverage:key-id`
   `hosting-p256-*` to every other role, the infrastructure role
   included, so an update of a receipt key stack that changes its key
   policy fails under the infrastructure role. That is also why the
   template sets `BypassPolicyLockoutSafetyCheck`
   ([Design choices](#design-choices-the-adr-leaves-open)).
10. Read the router key's version and compute the origin header as in
    [Router key](#router-key). Enable versioning on the release artifact
    bucket in the apps account.
11. Deploy the service stack using
    [Publishing a service release](#publishing-a-service-release)
    with `--create`, `Publish=false`, `CurrentReceiptKey=1`,
    `NextReceiptKey=2`, the certificate ARN, the abuse address of HA-27,
    `HostingTokenKeys` (the account service's hosting token public key
    entry, from `bin/rails hosting_tokens:generate_key`, see
    [infra/accounts/README.md](../accounts/README.md#hosting-tokens)),
    `ConcurrencyQuota` (the quota granted in step 4),
    `RouterKeyVersion` and the origin header, from a parameters file in the
    folder [Router key](#router-key) makes. Review and execute the change
    set and remove the folder afterwards.
    Test an app host through the distribution's
    `cloudfront.net` name with a `Host` header, then update with
    `Publish=true` and `HostedZoneId`. Before the account service or any
    Mac is directed to this service, and again after every upgrade of
    the service stack, initialize the web app places' count: until it is
    initialized every new web app's grant is answered `503 unavailable`
    with `Retry-After: 60`, and the Mac helper gives up after a few
    seconds ([Web app places](#web-app-places)). Every update of the
    stack that changes the control function (a new or an earlier
    `ArtifactKey`, a rollback) closes admission the same way until the
    count is recounted under that deployment. Invoke the figures function
    and check that the invocation reported no error, that the count is
    initialized and that it was recounted under the control function's
    current revision:

    ```bash
    aws lambda invoke --function-name leverage-hosting-figures \
      --query FunctionError --output text out.json   # must print None
    aws dynamodb get-item --table-name leverage-hosting-records \
      --key '{"pk":{"S":"WEB_APP_PLACES"},"sk":{"S":"WEB_APP_PLACES"}}' \
      --consistent-read --query Item.initialized.BOOL  # must print true
    aws dynamodb get-item --table-name leverage-hosting-records \
      --key '{"pk":{"S":"WEB_APP_PLACES"},"sk":{"S":"WEB_APP_PLACES"}}' \
      --consistent-read --query Item.build.S   # must print the next line's
    aws lambda get-function-configuration \
      --function-name leverage-hosting-control --query RevisionId --output text
    ```

    A figures invocation fails while the count is not initialized,
    while a mark could not be mended because it kept meeting another
    write, and when its pass over the count failed (a scan, a mark or
    the recount), even with the count already initialized (`out.json`
    names the error, and the function's log has
    `web_places_reconcile_failed`); one that finds another invocation
    initializing the count fails as busy. Invoke it again until all
    three checks pass; an initialization that stopped without giving its
    hold up (a timeout) holds the count for 11 minutes. Then wire the account service to
    the admin API by steps 2 and 3 of
    [Hosted apps in infra/accounts/README.md](../accounts/README.md#hosted-apps),
    not by hand. Its IAM administrator updates the IAM bootstrap stack
    with `HostingAccountId`, which gives the web and worker roles both
    actions a signed call to a function URL needs, on the function of the
    `AdminFunctionArn` output and in their own account:
    `lambda:InvokeFunctionUrl` with `AWS_IAM` authentication, and
    `lambda:InvokeFunction` only through a function URL. With the first
    alone the admin API answers 403. Then the account service's stack is
    updated with the admin URL (the service stack's `AdminUrl` output) as
    `HostingAdminUrl` and the parameters that go with it. This is
    [ADR 0031](../../docs/adr/0031-the-account-service-roles-call-the-hosting-admin-api.md),
    which amends ADR 0028's role scopes. The next step's teardown goes
    through the admin API, which answers only those roles.
12. Before the first customer app, make the verification deployment and
    run on it every isolation and placement check of
    [the spike](#the-spike-as-an-operator-checklist) that has no recorded
    pass: items 5, 6 and 7, and each line under [Unverified](#unverified)
    marked as a prerequisite of the first customer app. The verification
    deployment is disposable and is not a customer app: two made-up apps
    of two made-up hosted accounts, deployed through this hosting service
    as item 8 of the PRD's
    [Done when](../../docs/hosted-apps/PRD.md#done-when) describes, and
    torn down through the admin API once the results are recorded here.
    Item 7 runs against
    the placement guard attached at step 8; first run
    `infra/hosted-apps/attach-placement-guard.sh --check`, which fails
    unless the guard's four IDs are the network stack's. The PRD's bar is
    every wall and guard holding; if any check fails, no customer app is
    deployed. If the network stack is ever replaced, run
    `attach-placement-guard.sh` again first: the guard pins the old IDs
    and refuses every app function in the new network.
13. Deploy the alarms stack with `--capabilities CAPABILITY_AUTO_EXPAND`
    (its `Fn::ForEach` makes one subscription per `AlertEmails` address),
    with `AlertEmails`, `ConcurrencyQuota` (the quota granted in step 4),
    `ServiceReservedConcurrency` (the service stack's `RouterConcurrency`
    plus `ControlConcurrency`, 60 by default) and, when the owner's SMS
    forwarder runs, `SmsForwarderUrl` ([The alerts](#the-alerts)). Its
    metric filters read the service stack's log groups, so it comes after
    the service stack. Every recipient
    confirms the subscription email, and the forwarder its first message.
    Then set
    one alarm to `ALARM` with `aws cloudwatch set-alarm-state` and check
    that its email arrives, which proves CloudWatch can use the topic's
    key; the next evaluation sets it back.
14. The database needs no bootstrap task: the hosting service runs its
    whole grant script through the Data API on every deploy, each
    statement safe to repeat (ADR 0030, Database). Confirm only that the
    writer shows the parameter group `leverage-hosting-apps` as `in-sync`;
    reboot the writer once if it shows `pending-reboot`.
15. Run `infra/hosted-apps/check-guardrails.sh`.
16. Copy the public keys from the control API's `GET /v1/keys` into
    `HostedEndpoints.publicReceiptKeys`
    (`mac/Sources/LeverageKit/HostedEndpoints.swift`), which a public
    build writes to the API's `LEVERAGE_HOSTING_KEYS`, and into the managed
    installer's pinned `receipt-keys.json`, as step 2 of the PRD's [build order](../../docs/hosted-apps/PRD.md#build-order)
    and [Public keys](../../docs/hosted-apps/hosting-api.md#public-keys)
    say. The Mac never fetches them.
17. Point the Mac's configuration at the service stack's `ControlUrl`
    output; there is no control host alias yet. The account service has
    the admin URL since step 11.

## Who deploys

Only the operator deploys the hosting service, and only from a checkout of
`main` at a commit whose CI and Docs runs have passed. No one deploys from
a branch or a pull request: `release_service.py` takes a full commit SHA,
and [`require_main_ci.py`](../../scripts/require_main_ci.py) refuses one
that is not a `main` push with both workflows successful, before the script
builds or contacts AWS. The operator signs in with a named AWS CLI profile
whose identity is in the apps account (`OrganizationAccountAccessRole`,
reached from the shared account's operator login), and checks it with
`aws sts get-caller-identity` first. The script refuses a profile outside
the account of `--role-arn`. The operator does not assume
`leverage-hosting-infra`: that role is the CloudFormation service role
passed as `--role-arn`, which only CloudFormation can assume, so the
stack's changes run under it and not under the operator's own rights.

The command is the one under [Publishing a service release](#publishing-a-service-release).
The script creates a change set and does not execute it. The operator
reviews it and executes it, then runs `check-guardrails.sh` and the figures
and control revision checks of [Operator checks](#operator-checks) and
step 11 of [Provisioning order](#provisioning-order). Other stacks are
deployed by hand in the same way, each from reviewed `main`.

## Publishing a service release

Use the release script from the current operator checkout to create the
change set. It needs Docker and GitHub CLI access to the repository.
Supply the full SHA of the release commit on `main`.

```bash
AWS_PROFILE=<apps-profile> python3 -I infra/hosted-apps/release_service.py \
  <source-sha> --artifact-bucket <versioned-artifact-bucket> \
  --role-arn <cloudformation-role-arn>
```

Use `--parameters <file>` to change stack settings. The file is a JSON
array of `ParameterKey` and `ParameterValue` pairs. An update carries
forward the other settings. For the first deployment, add `--create`
and pass the initial stack settings in the file. The script sets
`ArtifactBucket`, `ArtifactKey`, `ArtifactObjectVersion` and `Runtime`.

The script checks the source commit with
[`require_main_ci.py`](../../scripts/require_main_ci.py) before it builds
or contacts AWS. It reads both the Lambda code and the service template
from that commit. Docker installs the locked gems and loads the Ruby
handlers in the pinned AWS SAM Ruby 3.4 build image for arm64 Linux. The
script uploads the ZIP to a key containing the source SHA and the ZIP's
SHA-256 digest, checks the checksum S3 returns and pins the returned
object version in all service functions. Keep released object versions
available for rollback. The AWS profile and CloudFormation role must
belong to the apps account. The profile needs access to upload to the
versioned bucket, and the CloudFormation role needs access to read its
object versions.

Choose a commit with `ArtifactObjectVersion` in its service template.
Use the [rollback procedure](#rollback-and-teardown) to return to an
earlier deployed release.

Review the printed change set in CloudFormation and execute it when
approved. After it completes, run the figures and control revision
checks from step 11 of [Provisioning order](#provisioning-order).

Before a Mac release, check that the deployed service accepts every field
the release's helper sends. The service answers `400 invalid_request` to
a field it does not know, and the helper does not try a `400` again.
Set share's `share_sequence`
([hosting-api.md](../../docs/hosted-apps/hosting-api.md#set-share)) is
such a field: deploy the service release that accepts it before any Mac
release that sends it, and never roll the service back past that
release while such a Mac release is out
([Deployment](../../docs/DEPLOY.md#hosted-apps)).

A release that adds a scheduled function updates three stacks, in this
order. The daily wake (`leverage-hosting-wake-database`) is one:

1. The roles stack, by the IAM administrator: it adds the schedule's role
   (`leverage-hosting-schedule-wake-database`) and lets the jobs role
   write the function's log streams.
2. The service stack, through `release_service.py` as above: the log
   group, the function, its retry setting and the schedule.
3. The alarms stack: the function's `-errors` and `-silent` alarms.

If the service stack goes first, its schedule names a role that does not
exist yet. Whether EventBridge Scheduler then refuses the schedule, which
fails the update and rolls it back, or accepts it and fails each invoke
(no wake, no `Errors`, only the `-silent` alarm once it exists) has not
been tried. The function's own log lines are refused until the jobs
role's grant is there. The alarms stack goes last so its `-silent` alarm
does not start before the function and its schedule.

## Router key

The data stack holds the secret `leverage-hosting/router`, one generated
64-character value under the JSON key `key`. The router reads it at the
version the service stack's `RouterKeyVersion` names, never at whatever
version is current, so a key written to the secret changes nothing until
a stack update names its version. The router derives two values from that
key with HMAC-SHA256 and a fixed label each, lower-case hex: the gate
cookie's key with the label `gate`, and the value of the
`X-Leverage-Origin` header CloudFront adds with the label `origin`. The
service stack's `OriginSecret` must always be the header of the key of
`RouterKeyVersion`. While a change of key is under way,
`PreviousRouterKeyVersion` names the version before it, and the router
accepts that version's header too; it is empty otherwise.

A key or a header is only ever written inside one fail-fast subshell that
sets `umask 077` first and makes a new folder for its files, so a failed
step stops before anything is written elsewhere. For the first service
stack deploy, this writes the current version's ID and its header to a
new folder and prints the folder's path, without putting the key on a
command line:

```sh
(
  set -eu
  umask 077
  dir=$(mktemp -d)
  cd "$dir"
  aws --profile "$AWS_PROFILE" --region us-east-1 secretsmanager get-secret-value \
    --secret-id leverage-hosting/router --output json |
    python3 -I -c 'import sys, json, hmac, hashlib
value = json.load(sys.stdin)
key = json.loads(value["SecretString"])["key"].encode()
open("router-key-version.txt", "x").write(value["VersionId"] + "\n")
open("origin-secret.txt", "x").write(hmac.new(key, b"origin", hashlib.sha256).hexdigest() + "\n")'
  version=$(tr -d '\n' <router-key-version.txt)
  aws --profile "$AWS_PROFILE" --region us-east-1 secretsmanager update-secret-version-stage \
    --secret-id leverage-hosting/router --version-stage "leverage-router-keep-$(printf %.12s "$version")" \
    --move-to-version-id "$version"
  echo "$dir"
)
```

The folder can be read only by you. Put the service stack's parameters
file in it, with `RouterKeyVersion` and `OriginSecret` from the two files
and `PreviousRouterKeyVersion` left empty, and remove the folder once the
stack is deployed.

Secrets Manager deletes old versions that carry no staging label as
versions accumulate, and `AWSCURRENT` and `AWSPREVIOUS` move with every
new version. So each version the stack may name carries a retention label
of its own, `leverage-router-keep-` and the first 12 characters of its
ID, put there above for the first version. The label is added before the
stack names the version, and `change-router-key.sh` removes it only right
after an update of its own has succeeded and a fresh read of the stack
shows the version in neither `RouterKeyVersion` nor
`PreviousRouterKeyVersion`. A run that stops, or whose change set is
refused, removes nothing, so a stale run can never take the label off a
version another operator's change put in use. A version abandoned by a
failed update keeps its label; remove it by hand once the stack names it
nowhere, if you want Secrets Manager to delete it.

### Changing the key

[`change-router-key.sh`](change-router-key.sh) changes the key with no
403. Run it from the repository with the apps account's profile, at a
quiet hour:

```sh
AWS_PROFILE=<apps account profile> infra/hosted-apps/change-router-key.sh
```

It works in a private folder of its own, removed when it ends, also
after a failure, and puts neither the key nor the header on a command
line. In order, it:

1. writes a new key as a new version of `leverage-hosting/router`, with
   its retention label, which the router does not read yet;
2. updates the service stack: `RouterKeyVersion` becomes the new version,
   `PreviousRouterKeyVersion` the version before it and `OriginSecret`
   the new version's header. CloudFormation updates the router before
   the distribution, which depends on it through the router's function
   URL, and the new configuration starts every router environment afresh,
   so every router accepts both headers before any edge location sends
   the new one;
3. waits until the distribution is deployed, when every edge location
   sends the new header;
4. updates the stack again with `PreviousRouterKeyVersion` empty, and
   the previous header is refused from then on;
5. removes the previous version's retention label, as above.

It first adds the retention label to the versions the stack names, if
they lack it. It uses the stack's own template: only `--migrate` passes
one, and no environment variable changes that.

It reads the stack in one call each time, and a failed read stops it
before it writes anything: it never takes a read that failed for an empty
`PreviousRouterKeyVersion`.

Each update is a change set that the script executes only if the stack
still names the versions it read, and CloudFormation itself refuses to
execute a change set made before another update of the stack. So two
operators need not agree who goes first: a second change stops the one
that would overwrite it, and since the router reads only the versions
the stack names, nothing written to the secret meanwhile changes what it
uses. The stack always holds a matching pair of key and header. The
script refuses to start while the service stack has an update in
progress.

Every gate cookie stops working at step 2, since the gate key is the
current key's alone, so every visitor of a private app opens it again.
Shared static sites served from the bucket are not affected.

Then open a private app and a web app through their addresses and check
that neither answers 403.

Rollback:

- If the update of step 2 fails, CloudFormation rolls back to the
  previous version and its header, and the script stops. The new version
  stays in the secret, unused. CloudFront may already have started to
  send the new header, which the router stops accepting when it is
  rolled back, so a rollback can cause 403s until the distribution is
  deployed again (`aws cloudfront wait distribution-deployed`). Check
  the apps then, and run the script again for a new key.
- If the script stops after step 2, for any reason, the stack keeps
  `PreviousRouterKeyVersion`, and the router still accepts both headers.
  Run the script again: it sees the change that did not finish, waits
  for the distribution and carries out step 4 only.
- To go back to the previous key after a change completed, run the
  script with that version's ID, which the change printed as the
  version it moved from:

  ```sh
  AWS_PROFILE=<apps account profile> infra/hosted-apps/change-router-key.sh --to <previous version ID>
  ```

  It adds the earlier version's retention label again, then makes the
  same two updates as a change: the earlier version current with the
  later one as previous and the earlier version's header, a wait for the
  distribution, the previous cleared. Both versions keep their labels
  through the update and CloudFront's move; the later one's goes last.
  It writes no new key, and stops before any update if Secrets Manager
  no longer holds the earlier version.

### Moving from key slots

A service stack deployed with `RouterKeySlot` moves to `RouterKeyVersion`
with the key the router uses now, whichever slot holds it:

```sh
AWS_PROFILE=<apps account profile> infra/hosted-apps/change-router-key.sh \
  --migrate --source-sha <full checked main SHA> \
  --concurrency-quota <the granted quota of step 4>
```

The earlier router reads its slot's secret at its current version. The
move replaces the router's code so it can use `RouterKeyVersion`.
Before writing the key, `--migrate` runs the same source check, package
build and versioned upload as [a service release](#publishing-a-service-release).
It uses the artifact bucket and CloudFormation role from the stack.
`service.yaml` requires `ConcurrencyQuota` ([Web app places](#web-app-places)):
a stack that does not have it yet stops the run, before anything is
written, unless `--concurrency-quota` gives it; a stack that has it keeps
its value when the option is left out.

1. It reads `RouterKeySlot`. For slot `a`, the version is the current
   version of `leverage-hosting/router`. For slot `b`, it copies the
   current key of `leverage-hosting/router-b` into a new version of
   `leverage-hosting/router` and makes it that secret's `AWSCURRENT`,
   never putting the key on a command line. Either way, a router
   environment that starts during the update finds the key CloudFront's
   header is made from, whichever code and secret it has at that moment.
2. It gives that version its retention label, then updates the service
   stack with the checked commit's `service.yaml` and the package's
   `ArtifactKey` and `ArtifactObjectVersion`. It sets `RouterKeyVersion`
   to the router key version, drops `RouterKeySlot` and preserves the
   other stack settings, including `OriginSecret`.
3. Then update the roles stack, whose router role no longer reads
   `leverage-hosting/router-b`, and the data stack, which no longer
   exports it. The service stack must be moved first: while it still
   reads slot `b`, either update would end the router's access to its
   key. The secret `leverage-hosting/router-b` is kept by its retain
   policy and can be deleted by hand afterwards.

The move uses the change set check of a change of key. A stack that
already has `RouterKeyVersion` is refused, and a change of key on a
stack with `RouterKeySlot` stops and asks for `--migrate`.

## The DNS Firewall's names

The allow list holds the cluster's exact endpoint names, a parameter,
rather than a wildcard on the account's RDS DNS suffix. The suffix would
also allow names that do not exist, which are still sent to the public
resolvers and so carry data out; exact names allow nothing else. The cost
is step 8 after any change of the cluster's endpoints. The allow rule
trusts the CNAME chain behind an allowed name, and every other name gets
an empty answer. The firewall fails closed: `FirewallFailOpen` is
`DISABLED` by default, and no resource sets it, because CloudFormation
refuses a `FirewallConfig` that sets the default and the stack rolls back
(the spike). `check-guardrails.sh` checks it.

## Timeouts

Each wait of a deploy or a wake, the figure that governs it and what the
spike of 2026-12-02 measured, with its checklist item. No wait is shorter
than a duration it must allow. The only one that was, a Data API
statement on a paused cluster, which had no wait at all, now waits up to
60 seconds. The wait is per statement, not per step, measured on a
monotonic clock from the statement's first request, with each request's
own time counted: the clock is read again after each pause, and a
repeated request starts only with two whole seconds left and is given
one of them to connect and the rest to read, so connecting and reading
together fit what is left. The clock is read once more when the answer
is there, and an answer that came after the wait is not taken. Every Data API caller has it (the deploy worker's
database step, a removal or account teardown, the hourly figures) except
the minute's database guard, which waits for none. A removal or teardown
that begins while a deploy is inside a step leaves nothing behind: the
database step asks before each `CREATE` and once more at its end, and
stops if the app is being removed. It drops nothing itself, since the
app may be live with its route not yet retired. Every run of the
deploy worker whose deploy matches its grant and app ends by finishing a
removal of that app that has begun. It runs the removal's own steps, the
route first and then the function, database and login, repository and
site files, or, for an app already removed, also one whose removal ended
while this run was looking, deletes only what it still
holds; a deploy that does not match deletes nothing. A removal that
failed because the deploy was making something at that moment is
finished this way; if finishing fails, Lambda's two retries of the deploy
worker run it again, as its own two retries do for the teardown worker.
The receipt is stored only while the app is still live on that deploy
and its account may deploy, so a take-down that comes first, even while
the receipt is signed, leaves the deploy failed. A deploy whose receipt
was stored stays succeeded: "failed" is never written over it, whatever
went wrong in the answer to that write or after it. The site unpacker is a
function of its own and can go on writing after the deploy worker
stopped waiting for it, so the deploy worker records, before it asks,
until when that unpacker may be writing, one record for each request
and only while the app is not being removed; a removal reads the records
with a strongly consistent read, deletes the site's files, waits until every
recorded unpacker has ended (the record gone, or its time passed, at
most the unpacker's 600 seconds and a margin after the answer was given
up), deletes the files again and only then ends. One run waits at most
`Remover::UNPACK_PATIENCE`, 660 seconds; past that it fails with the app
still `removing`, and the next run goes on.

| Wait | Where | Value | Governed by | Measured |
| --- | --- | --- | --- | --- |
| A `GET` or `HEAD` before "Waking up" | `Router::GET_WAIT` | 5 s | HA-17: 5 s | The page reached the browser at 6.1 to 6.5 s; the app's first byte came at 16.9 to 18.5 s (item 1) |
| Any other method | `Router::OTHER_WAIT` | 30 s | HA-13, HA-17: 30 s | As above |
| The router function | `Router` in `service.yaml` | 35 s | Above the 30 s wait | — |
| CloudFront's wait for the router | `OriginReadTimeout` | 45 s | HA-13: 45 s | — |
| "Waking up" reloads, `Retry-After` | `Router#page`, `RETRY_AFTER` | 5 s | The hosting API: 5 s | — |
| An app's function | `Deployer::TIMEOUT` | 60 s | HA-13: 60 s | An invocation the router left ran 15.7 s (item 11) |
| The daily wake's statement while the cluster resumes | `Jobs::WAKE_WAIT`, `WakeDatabase` in `service.yaml` | 150 s; the function 180 s | ADR 0030, Waking and warm invokes: longer than the longest resume seen | About 75 s after 24.1 hours paused, 113 s after about 30 hours (3 and 5 December 2026) |
| Each Data API statement while the cluster resumes: deploy worker, removal and teardown, figures | `DataApi::RESUME_WAIT` | 60 s per statement; none for the minute's guard | No requirement states a figure; ADR 0030, Waking and warm invokes, cites AWS's resume of about 15 s, and 30 s or more after a day asleep | The resume took 14.2 to 15.2 s (item 1); after about 30 hours paused, 113.2 s, answered `DatabaseResumingException` until 81.5 s (5 December 2026, item 2) |
| A new app function leaving Pending | `Functions::WAIT_ATTEMPTS` × `WAIT_SECONDS` | 300 s | None | 220.9 s for the first function in the network, 7.8 s for the next (item 8) |
| Each step of a function update | The same | 300 s | None | 5.8 s and 8.0 s (item 8) |
| The migrate event | `Deployer::TIMEOUT` | 60 s | HA-13: 60 s | 3.1 to 6.7 s (item 8) |
| The health check | `Deployer::HEALTH_CHECK_SECONDS` | 120 s in all; each probe waits at most what is left, and an answer after that does not count | The Live app card: 2 minutes | 0.1 s (item 8) |
| The site unpacker | `SiteUnpack` in `service.yaml`, `Deployer::UNPACKER_TIMEOUT` | 600 s; the deploy worker waits 610 s for its answer | None | — |
| A removal waiting for a site unpacker | `Remover::UNPACK_PATIENCE` | 660 s in one run, asking every 5 s | Above the unpacker's 600 s and the 30 s margin, under the teardown worker's 900 s | — |
| The deploy worker | `Deploy` in `service.yaml` | 900 s | Lambda's limit | Push to health check 243 s for the first app in the network, then 15.9 s, and 23.9 s for an update (item 8) |
| The helper following a deploy | `HostedTimings.followAtMost` | 900 s | None | As above |
| A deploy request's silence | `hosted_request_timeout` | 120 s, the helper reporting every 30 s | FR-180 | Reports go on while the deploy runs, so its length does not count |

Two figures disagreed with what was measured
([question 41](../../docs/IMPLEMENTATION.md#questions-for-the-owner)):
"Waking up" within 5 seconds holds for the router's own wait, but the
visitor sees it about 1.4 seconds later, after the router's cold start,
CloudFront and TLS; and the cluster paused within 10 minutes of the last
request in 4 of 5 cycles, and after 10.2 minutes in one (item 3). The
overnight ruling of 2026-12-07 under the owner's delegation (owner
confirms) reads HA-17's 5 seconds as the router's wait, accepts the
pause measured below and sets the documented bound to 15 minutes; no
setting changes. On
the deployed service on 5 December 2026, "Waking up" reached the client
13.0 to 13.9 seconds after the request, and the cluster paused about 13
minutes after the last request
([results](#results-of-5-december-2026)). The database's resume after
about 30 hours paused, 113.2 seconds, is longer than the 60 seconds a
Data API statement waits (`DataApi::RESUME_WAIT`); that resume was
accepted for launch, and the wait is unchanged.

## Design choices the ADR leaves open

- The placement guard tests each VPC key in its own statement: a missing
  key (`Null`) and a value outside the allowed ones
  (`ForAnyValue:StringNotEquals` for the subnet and group lists). The
  deploy worker must send `VpcConfig` on every `UpdateFunctionConfiguration`
  of an app, since a request without it may carry no VPC keys.
- The placement guard exists only once `AppsVpcId` is set, because the
  organization stack is made before the network (step 2), and whenever it
  exists it is attached to the apps account. Two rules keep the four
  network parameters together, so that a subnet or group set without the
  VPC cannot leave the guard out without a word, and refuse one subnet or
  the same subnet twice, which would refuse every app function the deploy
  worker places in the other. The subnets are two parameters, not a list,
  because a rule cannot count a list's members. The rules cannot tell the
  network's IDs from other well-formed ones: the stack is in the
  management account and reads nothing of the apps account, and a
  resource that did (a function with a role into the apps account) would
  put a Hosted apps workload in the management account, which runs none.
  So `attach-placement-guard.sh` passes the four IDs from the network
  stack's outputs, and its `--check` compares them. `test_templates.py`
  evaluates the template for each bootstrap step and every combination of
  the network parameters: which values it refuses, and which guards exist
  and what each binds. It also fails on any service control policy whose
  targets can resolve to none: no `TargetIds`, `AWS::NoValue`, an empty
  list or `If` branch, or a parameter with an empty default that no
  unconditional rule requires. Its one exception, by name, is the region
  guard, whose `TargetIds` line says why it waits.
- The guard on disabling, deleting or changing the policy of a key covers
  every KMS key whose `leverage:key-id` tag matches `hosting-p256-*`, the
  tag each receipt key stack sets, so a new receipt key is covered without
  an update and the alarm topic's key is not. The same guard denies
  removing that tag or setting it to a value outside `hosting-p256-*`, and
  deleting or repointing an `alias/leverage-hosting-receipt-*` alias;
  only the infrastructure role may create one, for a new receipt key
  stack. Changing a receipt key stack's key policy or alias, or deleting
  the stack's alias, therefore needs the break-glass role, and a deleted
  receipt key stack keeps its alias as it keeps its key. Because the
  guard also binds the infrastructure role, the receipt key template sets
  `BypassPolicyLockoutSafetyCheck`: without it KMS refuses to make the
  key, as the first deployment showed.
- Only the deploy role may pass the app execution role, and the control,
  admin, jobs, deploy, teardown and site unpacker roles may pass no other
  role;
  CloudFormation's infrastructure role passing the hosting roles to their
  functions is unaffected.
- The control API, the only hosting function with a public URL besides the
  router, runs as `leverage-hosting` alone: records, push grants, starting
  deploys and teardowns, and the receipt keys' public halves. The name is
  kept because the account service checks its calls against it, and the
  push role and the receipt keys' policies trust it. The admin API runs as
  `leverage-hosting-admin` and the scheduled jobs as
  `leverage-hosting-jobs`. The admin role holds no invoke on app
  functions, no Data API and no database administrator secret
  ([Roles of the admin API and the teardown
  worker](#roles-of-the-admin-api-and-the-teardown-worker)).
- A static site's layers are read by the site unpacker,
  `leverage-hosting-site-unpack`, whose role can only read the apps'
  repositories and write under `sites/`; the deploy worker invokes it and
  never reads a layer. The deploy role keeps `ecr:BatchGetImage` and
  `ecr:GetDownloadUrlForLayer` for Lambda's `CreateFunction` from an app's
  image, and no longer writes site files.
- Static sites (gate 1): a site's file is at most 4 MB. A shared static
  site is served by CloudFront from the sites bucket, through its cache,
  behind origin access control; the viewer function chooses that origin
  only for a name the edge key value store `leverage-hosting-edge` holds,
  which is a live, shared, static site of an active account that no admin
  made private. Every other request, private sites included, goes to the
  router, with `X-Leverage-Nonce` unique in its cache key, and the router
  sends no answer CloudFront may keep: `no-store`, or `private` for a
  shared app's own caching. The cache key holds no cookie, which is why a
  router answer must never be kept. Every function that writes a name
  entry updates the store (the control, admin, jobs, deploy and teardown
  roles hold `leverage-hosting-edge-writes`), and the hourly figures reconcile
  it. Every write names the store's ETag and is checked against the name
  entry after reading it; a withdrawal (before it deletes the name), and
  the deletion of a site's previous files, write the key `_fence` to
  change the ETag, so a write
  still in flight fails and is checked again
  ([hosting-api.md](../../docs/hosted-apps/hosting-api.md)). No app's
  name holds `_`, so the viewer function never looks `_fence` up.
  `infra/hosted-apps/test_viewer_function.mjs` runs the viewer
  function's code with Node; CI runs it in the accounts job.
- The edge store can keep a site that is no longer shared until the
  hourly reconcile in two cases: when both the store's delete and the
  name entry's withdrawal-pending mark fail, or when the read of the
  entry after a successful publish fails. The hourly job fails, and its
  alarm fires, when any name's mend fails.
- A deploy's switch is not sent after minute 15 of the deploy. Its
  connection, TLS and read waits are each bounded by the time left, not
  their sum, and DynamoDB may still commit a transaction whose answer did
  not come. The worker reads the deploy back and fails it only while it
  is unswitched; when the switch committed, it mends the edge and goes on
  to the receipt. So minute 15 is the submission deadline, not a cutoff
  for going live.
- The router's reserved concurrency (`RouterConcurrency`, 50) caps every
  app's visits together, not each app's: one busy app slows the others.
- A WAFv2 web ACL, `leverage-hosting-apps`, is on the distribution, with a
  rate rule blocking an address past `WafRateLimit` requests in 5 minutes
  (1,000 by default). It costs $5 a month, $1 for the rule and $0.60 per
  million requests.
- The control API has no CloudFront in front of it, so it has no WAF rate
  rule: its reserved concurrency (`ControlConcurrency`) and a per-client
  limit of 60 calls a minute in each execution environment bound it, a
  client being an IPv4 address or an IPv6 address's /64. It
  checks a hosting token's signature, audience and expiry with the account
  service's public keys (`HostingTokenKeys`, one, or two while the key is
  rotated) before it calls the account service, so a forged or random
  bearer costs no call, and it remembers for a minute a signed token the
  account service called invalid. Without any key (`HOSTING_TOKEN_KEYS`
  missing or empty) it answers every call that needs a token `503
  unavailable`, not `401 session_invalid`, so a missing setting never
  signs a Mac out.
- The daily wake (`leverage-hosting-wake-database`, 04:00 UTC) sends
  one Data API statement, `SELECT 1`, whether the cluster is awake or
  not, and waits up to 150 seconds for the answer, so that no pause lasts
  a day: after more than 24 hours paused the cluster can fall into a
  deeper sleep, whose resume took 75 to 113 seconds (ADR 0030, Waking and
  warm invokes). It logs `{"event":"database_wake","seconds":…}`, the
  time to the answer, which measures each day's resume; a wake that never
  answered fails the invocation, which
  `leverage-hosting-wake-database-errors` counts, and the next pause may
  then reach the deeper sleep; a wake that never runs at all is caught
  by `leverage-hosting-wake-database-silent`. A failed wake is retried
  once. The wake records no app activity, so the guard takes no
  `app_requests` path for it. If CloudWatch shows the wake's connection
  held for 3 minutes, the guard takes `connections_held` at about 04:03,
  sends its passes and backs off for 5 minutes; it finds the cluster
  quiet by about 04:10, and the cluster pauses its idle time after the
  last statement. On Mondays the weekly warm invoke also runs at 04:00
  and records app activity, so the guard takes `app_requests` until about
  04:03 instead. Either way the cluster is awake about 9 to 17 minutes a
  day for the wake, more if the guard finds a connection held again
  after it backs off; the cost model takes 13 (not measured). That pause ends at
  the next wake, minutes short of a day; whether AWS's deeper sleep
  begins exactly at 24 hours is not known.
- The database guard runs each minute, the schedule's finest rate, and
  returns at once while the cluster is asleep. Awake, it first decides,
  without a statement, whether an app may be using the cluster, because
  every statement it sends restarts the cluster's 300-second idle time: a
  guard that always ran kept the cluster awake with no app traffic
  (measured 5 December 2026). It runs when:
  - app code ran in the last 3 minutes: the router was invoked
    (CloudWatch's `Invocations`), or the hosting service ran the app
    itself, outside the router: a deploy's migrate and health check
    events and the weekly warm invoke, which record the time in the
    records table (`GUARD`/`APP_ACTIVITY`). A statement started by app
    code is therefore guarded for at least 3 minutes after the last
    request or event; one an app started with its timeout turned off and
    left running is ended only on the next path, up to about 13 minutes
    after app code last ran.
  - once app code has been quiet for 12 minutes, the cluster held a
    connection in each minute of the last 3 (`DatabaseConnections`
    Minimum), counting only minutes from 5 minutes after the guard's own
    last statements (`GUARD`/`SENT`), since the cluster has been seen
    holding a connection about 4 minutes after its last work. On this
    path the guard runs at most once in about 7 minutes, leaving the
    cluster more than its idle time in between.
  A minute with no CloudWatch datapoint counts as no request and no
  connection. Otherwise the guard sends nothing. Each awake run logs
  `{"event":"database_guard","path":…}`: `app_requests`, `draining`,
  `backing_off`, `connections_held` or `quiet`. When it runs, it makes
  four passes 14 seconds apart in one invocation, ending statements past
  30 seconds (the 25-second timeout, which the login can turn off for its
  session, and a margin) and sessions idle past 70 seconds (the 60-second
  idle timeout and a margin). Once a run it also sets both timeouts again
  on every app login that does not hold both values already, and removes
  either one set for a login in one database only. Each login waits at
  most a second for a lock, and one it cannot change is left for the next
  run. The statement is given at most 3 seconds; a failure logs
  `database_timeouts_failed` and the passes go on. Its first pass also
  closes any app database over 1 GB, as the hourly figures do: connection
  limit 0, then the login's sessions ended, then read-only and the revoke,
  best effort. One app's failure is logged and the others are still
  closed.
  The same pass drops what a stopped making or drop of an app database
  left on the cluster (`making_app_…`, `dropping_app_…`), for up to five
  apps the service may work on, each under its database lease
  (`database_leftovers_dropped`); a failure logs `database_close_failed`
  too.
- The timeouts are set on each login only (`ALTER ROLE … SET`), never on
  its database, which the login owns. A login can change its own role's
  settings too, so the guard sets them again and ends what they would
  have ended.
- The receipt key policy also requires `ECDSA_SHA_256` for signing.
- The router may list the sites bucket, so that a read of a file that is
  not there answers 404 rather than 403.
- The router's lines and Lambda's own lines for the router go to
  `/leverage/hosting/router`, so the figures query skips lines that are
  not the router's JSON.
- The cluster's parameter group also sets `rds.force_ssl`, since the
  apps connect with TLS (`sslmode=no-verify` in their database URL, see
  [the hosting API](../../docs/hosted-apps/hosting-api.md#events-the-hosting-service-sends-an-app)).
- The grant script grants the administrator each login, `GRANT <login> TO
  CURRENT_USER WITH INHERIT TRUE, SET TRUE`, before it creates or drops
  the login's database: on PostgreSQL 16 and later a role that is not a
  superuser may make a database another role owns only if it may `SET
  ROLE` to it, and drop it only if it inherits the owner's rights. Its
  `ALTER ROLE` of an existing login leaves out `NOSUPERUSER` and
  `NOREPLICATION`, which the administrator may not name (the spike, item
  4); the login never had either.
- The Lambda Web Adapter hands the invoker only the body of the app's
  answer to a pass-through event, not its status (the spike). The migrate
  step therefore needs the body `{"leverage": "migrate", "status": 200}`,
  and any other answer, an empty one included, fails the deploy.
- The deploy and teardown workers retry twice on an asynchronous failure.
- The service stack grants each function URL's callers both
  `lambda:InvokeFunctionUrl` and `lambda:InvokeFunction` through a function
  URL.

## Alarms

Every alarm of the alarms stack emails `AlarmEmail`. Lambda's `Errors`
metric counts only errors a function does not handle and timeouts. The
router, the control API, the admin API and the deploy worker handle every
error themselves: they answer 502 or 500, or mark the deploy failed, and
log one JSON line naming it. The alarms stack counts those lines with
metric filters into the `Leverage/Hosting` namespace and alarms on them:

| Alarm | Counts | Log group |
| --- | --- | --- |
| `leverage-hosting-router-failures` | `"event": "router_error"`, 5 in 5 minutes | `/leverage/hosting/router` |
| `leverage-hosting-control-failures` | `"event": "control_error"` | `/aws/lambda/leverage-hosting-control` |
| `leverage-hosting-admin-failures` | `"event": "admin_error"` | `/aws/lambda/leverage-hosting-admin` |
| `leverage-hosting-deploy-failures` | `"event": "deploy_error"`, with the step and the error class | `/aws/lambda/leverage-hosting-deploy` |
| `leverage-hosting-database-close-failures` | `"event": "database_close_failed"`, with the app | the figures' and the database guard's |
| `leverage-hosting-edge-reconcile-failures` | `"event": "edge_reconcile_failed"`: the hourly repair of the edge failed, so a site no longer shared may still be served from the edge | `/aws/lambda/leverage-hosting-figures` |
| `leverage-hosting-deploy-binding-mismatches` | `"event": "deploy_binding_mismatch"`: a deploy that did not match its grant, failed as `internal` | `/aws/lambda/leverage-hosting-deploy` |
| `leverage-hosting-site-unpack-failures` | `"event": "site_unpack_failed"`, with the deploy and a `reason` of `throttled` or `no_answer`: a static deploy failed as `function_failed` because the site unpacker was throttled or its answer never came | `/aws/lambda/leverage-hosting-deploy` |
| `leverage-hosting-web-app-places-full` | `"event": "web_app_places_full"`, with the `places`: a new web app was refused because every promised place is taken ([Web app places](#web-app-places)) | `/aws/lambda/leverage-hosting-control` |
| `leverage-hosting-web-places-reconcile-failures` | `"event": "web_places_reconcile_failed"`: the initialization or the hourly mend of the web app places' count failed, or a mark could not be mended; the figures invocation fails too | `/aws/lambda/leverage-hosting-figures` |
| `leverage-hosting-web-places-count-mismatch` | `"event": "web_places_count_mismatch"`: the hourly recount found the count apart from the marks it counts, and set it to the recount; a write moved one without the other | `/aws/lambda/leverage-hosting-figures` |
| `leverage-hosting-deploy-wrong-image` | `"event": "deploy_wrong_image"`, with the deploy, the app and an `outcome` of `restored`, `withdrawn`, `changed` or `pending`: a switched deploy was found serving a version that runs another image or that Lambda no longer has, or a version that was to go back runs another image, and again on every try of a repair still pending ([hosting-api.md](../../docs/hosted-apps/hosting-api.md#the-deploy-object)) | `/aws/lambda/leverage-hosting-deploy`, `/aws/lambda/leverage-hosting-teardown` |
| `leverage-hosting-deploy-async-events-dropped`, `leverage-hosting-teardown-async-events-dropped` | Lambda's `AsyncEventsDropped` metric, 1 in 5 minutes: the worker's asynchronous event was dropped without succeeding: after three failed attempts, which the `-errors` alarms also count, or, with no other signal, because it expired or was throttled before it ran | none: a Lambda metric of `leverage-hosting-deploy` and `leverage-hosting-teardown` |

The other lines the hosting service logs raise no alarm, each for a
reason. `test_templates.py` fails when a new event name is logged that
neither list holds.

- `edge_publish_failed` and `edge_publish_unsettled`: the hourly repair,
  whose failure is alarmed, publishes the name's target. Until then a
  newly shared static site is served through the router. A redeployed
  shared static site is worse: the failed publish leaves the previous
  version's prefix at the edge, so CloudFront can go on serving the
  previous version's files. After a redeploy of a shared static site,
  compare the edge store's value for the name
  (`aws cloudfront-keyvaluestore get-key --kvs-arn <EdgeStoreArn> --key <name>`)
  with the name's `target` in `leverage-hosting-names`, the live deploy's
  prefix; when they differ, the hourly repair has not yet run or has
  failed.
- `database_close_step_failed`: a best-effort step of closing a full
  database, which HA-12 does not count on.
- `budget_stop`, `edge_reconciled` and `database_wake`: not failures.
- `deploy_duplicate_worker`: not a failure; a second delivery of the
  deploy worker found the first one holding the deploy and stopped.
- `deploy_switch_found`: not a failure; a switch whose answer was lost
  had committed, and the deploy went on to its receipt.

An invoke of the site unpacker that fails in transport, before Lambda
receives it, has no Lambda metric; the deploy worker's
`site_unpack_failed` line with `reason` `no_answer` is what shows it.

`leverage-hosting-control-5xx` counts the control URL's 5xx answers,
503 `unavailable` among them, which no line names.
`leverage-hosting-site-unpack-throttles` counts throttled invokes of the
site unpacker from Lambda's side: the unpacker never runs, so its
`Errors` stays quiet, and the deploy worker fails the deploy as
`function_failed` and logs `site_unpack_failed` with `reason`
`throttled`. Every hosting function
has an `Errors` alarm, `leverage-hosting-<function>-errors` for the
admin, site unpacker, warm, daily wake, figures, database guard and
salt functions. `leverage-hosting-wake-database-silent` fires when the
daily wake was not invoked in the last day, missing data included; it
also fires in the first day after the alarms stack adds it, if that day's
wake has not yet run.
`leverage-hosting-database-guard-silent` fires when the guard, which runs
each minute with no retry, ran fewer than 3 times in 5 minutes twice
running. No alarm sees a guard that runs but leaves the cluster alone
because CloudWatch's capacity reading was missing or more than 3 minutes
old: the guard logs nothing on that path. An awake run logs the path it
took, `database_guard`, and that line is not alarmed (checklist item 3).

The router's 502 for an app's own failure is not a `router_error` and
raises no alarm: an app's errors are the app's, shown on its admin page.

## Web app places

Each web app reserves 2 concurrent executions from its first deploy until
it is taken down, whether it is used or not; a static site reserves none.
Lambda keeps 100 of the account's quota unreserved, and the router and the
control API reserve `RouterConcurrency` and `ControlConcurrency`, 60 by
default. The number of web apps is therefore (quota - 100 - 60) / 2: none
at the default quota of 10, 420 at 1,000, 1,020 at 2,200.

Two counts of places differ, and the runbook below keeps them apart:

- **Promised places** are the control API's own count. The service
  stack's `ConcurrencyQuota`, `RouterConcurrency` and `ControlConcurrency`
  reach the control function, which takes the places as that formula's
  whole number (`Config.web_app_places` in
  `hosting/lib/hosting/config.rb`; none when the quota is not set). A new
  web app's first grant raises a count item in `leverage-hosting-records`
  (`WEB_APP_PLACES`) in the same transaction that makes the app and marks
  it as holding a place (`web_place`), only while the count is below the
  places. The app's removal lowers it in the same transaction that marks
  the app removed and gives the account's place back. Past the places the
  grant is refused `403 web_app_places_full` with nothing made
  ([hosting-api.md](../../docs/hosted-apps/hosting-api.md#request-a-push-grant)),
  and the control API logs `web_app_places_full`, which
  `leverage-hosting-web-app-places-full` alarms on. The Mac helper stops
  such a deploy as it stops every refused grant: the Live app card says
  "Leverage's hosting turned the upload down".
- **Lambda reservations** begin only at a web app's first deploy, when the
  deploy worker reserves its 2. The places alarms below read them, so
  while promised apps have not deployed yet, admission can be full and
  those alarms still show room.

A web app holds a place from its making until its removal ends and its
function and database are gone, whatever its route: one whose route was
withdrawn because it ran another image keeps its place, and so does one
whose Waive kept a database or function another grant's deploy made.
The one
exception is a reserved web app whose first grant never completed (its
repository or credentials failed, and nothing asked again): one hour
after it was made, while it still has no grant, it holds none.

Every write that moves the count requires the count item to be marked
initialized, and a write that takes a new place also requires the item
to name the deployment the control function runs (`build`: the control
function's `RevisionId`, which the control and figures functions read
from Lambda each time, through `CONTROL_FUNCTION_NAME` and
`lambda:GetFunctionConfiguration` on that function alone). Lambda gives
the function a new revision with every change of its code or
configuration, so every update of the stack that reaches it moves it
on: a rollback, CloudFormation's own after a failed update, and a
deploy of an earlier `ArtifactKey` included. The artifact's key alone
would not do: the same artifact deployed again would trust the count a
release in between left. So admission fails closed until the count is
initialized, and again after every such update until it is recounted
under the new deployment: a release that ignored the count (a
rollback) may have made web apps it never counted. A new web app's
grant, or one that takes back a place, is answered `503 unavailable`
with `Retry-After: 60` and nothing made. The figures initialize it. One
pass at a time holds the item (`initializer`, for 11 minutes, longer
than the figures function's timeout), in the write that makes it not
initialized; another pass meanwhile fails as busy. Under that hold they
read every web app with a strongly consistent scan and mark each as
holding a place or not, each in a transaction that also checks the hold
is still theirs, so only they write marks meanwhile. Then they write the
number of web apps marked as holding a place together with the
initialized mark and the release, only while the hold is still theirs,
and give the hold up. A removal that ends meanwhile keeps its mark, so
it is counted, and the next mend gives its place back. A pass stopped by
a transaction conflict or a failure gives its hold up, leaves the item
not initialized and makes the invocation fail; the next pass begins
again and rewrites only the marks that are still wrong. Step 11 of [Provisioning order](#provisioning-order)
initializes the count before the service takes traffic, so a running
service never answers this `503` in normal operation. A write of the
count refused while the item was not initialized, or full, is read
again: the claim is tried again while the read shows room, and refused
`web_app_places_full` only when it shows none.

The hourly figures mend the promised count from the app records, each app
in a conditional transaction of its own, so an app made, granted or
removed meanwhile keeps what its own write gave it:

- a web app that holds a place and is not marked as holding one is
  marked and counted: one a build that kept no count made, or one such a
  build granted or deployed after its place was given back (after a
  rollback and an upgrade);
- a web app marked as holding a place that holds none (removed by such a
  build, or a reservation whose first grant never completed) gives its
  place back, only while it is still as read: a grant that completes
  meanwhile keeps the place;
- an unmarked web app that holds none (an abandoned reservation such a
  build made) is marked as holding none, with the count left as it is: it
  never raised it.

A later grant for the task of an app that holds no place takes one under
the places, as a new web app does; a grant or a live route a build
without the count gave it is counted beyond them.

An app whose mend keeps meeting another write is tried again a few
times; one still left makes the invocation fail. A failed mend logs
`web_places_reconcile_failed`, which
`leverage-hosting-web-places-reconcile-failures` alarms on.

After the mend the figures recount: they read the count, then every web
app (strongly consistent), then the count again. Every move of the count
also counts itself (`moves`), so when the count did not move meanwhile,
the number of apps marked as holding a place is what it should be. A
difference is logged as `web_places_count_mismatch`, which
`leverage-hosting-web-places-count-mismatch` alarms on, and the count is
set to the recount, only while it has still not moved.

An abandoned reservation whose place was given back keeps that through
its removal: it never had a grant nor went live, so it is not counted
again while it is removed.

The count is of web apps this service made, not a live reading of the
quota: a quota lowered below what is promised, or concurrency reserved
outside this service, can still leave a new web app's deploy failing
`function_failed` at its function step, which the places alarms report.
Apps that are no longer used keep their places; nothing expires them.

- `leverage-hosting-app-places-near-cap` fires at 80 percent of the places
  reserved in Lambda, and `leverage-hosting-app-places-full` when none is
  left. Both compute the reservations as Lambda's
  `ClaimedAccountConcurrency` less `UnreservedConcurrentExecutions`,
  against `ConcurrencyQuota`. A quota that leaves no place at all, because
  the service stack's reservations take all of it above the 100
  unreserved, sets off both.
- `leverage-hosting-concurrency-near-quota` fires at 90 percent of the
  quota claimed, reservations included.
- When `leverage-hosting-web-app-places-full` fires, every promised place
  is taken, whatever Lambda shows: read the count item `WEB_APP_PLACES`
  in `leverage-hosting-records` and compare it with the places.
- When any places alarm fires: request a higher quota (step 4), then
  update the alarms stack's and the service stack's `ConcurrencyQuota`;
  until then, take down apps that are no longer used through the admin
  page.

## Image store

Each app's images live in its own ECR repository, `apps/<app id>`. The
hosting service bounds them itself (HA-29); no ECR lifecycle policy is
used, because an image count rule cannot spare the images listed under
"What is kept".

- A deploy whose image is over 1 GiB by its compressed size in ECR, or
  whose size ECR does not report, fails `image_invalid` at its first
  step, before any function, database or file is made. The cap applies
  to the image a deploy runs.
- The hourly figures read each live or reserved app's repository once,
  1,000 images to a call. They record `image_size_bytes`, the live
  image's size, and `repository_size_bytes`, the sum over every image.
- Every image read that the app is not keeping is handed to a teardown
  worker by its digest, at most 500 for an app each hour. The worker
  reads the app again and deletes each through the check the cleanup and
  a Waive use, and logs `images_pruned` with the number deleted. An app
  with more than 500 such images takes more than one hour: each hour's
  500 begin where the last hour's ended.
- An image ECR answers that it did not delete, such as one an image
  index still names, logs `image_delete_refused` with the app, the
  digest and ECR's `code`. It stays and is handed over again in a later
  hour.
- The figures log the sum over the live and reserved apps as
  `"event": "image_store_size"` with `bytes`, `repositories` and
  `unread`, before the mends and the sweep.
  `leverage-hosting-image-store-size` fires when the sum is over 300 GB
  for two hours running, twice the PRD's 1,000 apps of about 150 MB each.
  The apps' `repository_size_bytes` in `leverage-hosting-records` show
  which repository grew.

### What is kept

- The live image.
- Every image a Waive could put back: the one the live deploy replaced,
  the one the deploy before it replaced, and so on back, up to a deploy
  whose replaced version was already deleted. A succeeded deploy's
  cleanup deletes the version two back, so this is normally one image.
- The same images while the app is reserved after a repair withdrew
  its route, when it names no live image. That covers a repair that has
  yet to put the earlier version back. It also covers one that ended
  with nothing to put back: the app stays reserved, and those images
  are kept until its next deploy goes live.
- The newest grant's image while its deploy runs or may still start.

A deletion is marked first, and only while the app still has the same
newest grant and the same live or withdrawn deploy as when it was read.
A grant for a digest being deleted is refused until the deletion ends.
The deploy worker itself deletes nothing at the end of a failed run
(the table in `deployer.rb`); the hourly pass does. Retry deploy takes a
new grant and pushes again.

### When a repository is not read

The reads of all repositories have 240 seconds between them in one run,
and one repository is read for at most 10 calls. A repository that is
not read whole logs `image_store_read_failed` with the app and `error`: the
error's class, `out_of_time` or `too_large`. Then:

- its `repository_size_bytes` stays as last recorded, and the sum counts
  that value, or what was read of it when that is more;
- what was read of it is still handed over for deletion;
- the other apps, the mends and the sweep go on, and the run fails at
  its end, so the figures function's `Errors` alarm fires.

Each hour starts from another app, so the same repositories are not the
ones left unread every time. A hand-over to the teardown worker that
fails logs `image_prune_not_started` and fails the run at its end in the
same way; the next hour hands the digests over again.

The registry token a grant hands over is ECR's regional authorization
token, which AWS documents as valid for 12 hours. The grant's own `expires_at` bounds only
when a deploy may start.

No new permission is needed. The teardown worker deletes with the
`ecr:BatchDeleteImage` it already has and is handed the digests, so it
lists no repository; the figures function reads with its
`ecr:DescribeImages`.

## The shared cluster's connections

Every app's login may hold 5 connections, and each web app runs in up to 2
environments, all on the one cluster. When the apps hold every connection
the cluster allows, every other app's database connection fails. The
ceiling, the writer's `max_connections`, is not measured: AWS derives it
from the cluster's 2 ACU maximum, a few hundred, and a minimum capacity of
0 may set it otherwise. After the first deploy, read it as the
administrator (`SHOW max_connections` through the Data API) and set the
alarms stack's `DatabaseConnectionsThreshold` to about 80 percent of it;
until then it is 300. The alarm `leverage-hosting-database-connections`
fires at that many connections for 3 minutes in 5. The connection
arithmetic was never exercised in the spike, whose quota left no room to
reserve concurrency.

## Operator checks

The first two checks are read only, need `AWS_PROFILE` and
`APPS_ACCOUNT_ID`, and stop unless the profile is in that account.

- `check-guardrails.sh` checks the apps VPC for internet gateways, NAT
  gateways, endpoints and any route but the local one, the security
  groups' rules, the DNS Firewall's association, rules and fail-closed
  setting, the cluster's capacity (at most 2 ACU), Data API, roles and
  extensions, a monthly budget equal to the alarms stack's
  `MonthlyBudget` parameter whose one notification is at all of it spent
  (a percentage; Budgets leaves the default `ThresholdType` out of its
  answer), the owner's 19 spend alerts and no other, the router's and the
  control API's reserved concurrency, the control role's lack of database
  and app rights and its one managed policy, `leverage-hosting-edge-writes`
  (roles.yaml's `EdgeWrites`), whose ARN must be the account's own and
  whose default version's document must equal the template's, the site
  unpacker role's actions, the receipt keys' spec, state, signing deny,
  `leverage:key-id` tag and alias, and the app execution role. Each
  permission check compares with what `roles.yaml` declares rather than
  searching for a bad name: the control role may invoke exactly the
  deploy and teardown workers, and no action pattern of it may match a
  Data API action or `secretsmanager:GetSecretValue`, read as IAM reads a
  pattern; the site unpacker holds exactly its five action and resource
  pairs; the app role exactly its six network interface actions on `*`;
  the signing deny names exactly this account's deploy role; and no
  allow of these roles works by exclusion (`NotAction`, `NotResource`).
  An AWS call that fails, a listing included, fails the check that reads
  it; it is never read as an empty answer.
- `check-receipt-signatures.sh` is the monthly receipt check of
  ADR 0030: it counts the successful `kms:Sign` calls on every receipt key
  in CloudTrail's event history over the last 30 days and the `DEPLOY#`
  records in `succeeded` state whose `signed_at` falls in the same window,
  and fails when the counts differ. A deploy whose receipt was signed but
  which then failed counts as a difference to explain.

Both find the receipt keys through the receipt key stacks' exports,
`LeverageHostingReceiptKeyNArn`, not through the aliases.

- `attach-placement-guard.sh` needs `APPS_PROFILE`, `MANAGEMENT_PROFILE`
  (and `MANAGEMENT_REGION` if the organization stack is not in us-east-1)
  and `APPS_ACCOUNT_ID`, and stops unless the first profile is in that
  account and the organization stack guards it. It reads the network
  stack's `VpcId`, `SubnetAId`, `SubnetBId` and `AppsSecurityGroupId`
  outputs with the apps profile. With `--check` it is read only: it fails
  unless the organization stack's `AppsVpcId`, `AppsSubnetAId`,
  `AppsSubnetBId` and `AppsSecurityGroupId` are exactly those. Without
  it, it updates the organization stack with those four, every other
  parameter keeping its value, waits for the update and then checks. A
  stack that has the four parameters keeps its template. One made from
  an earlier `organization.yaml`, which had the subnets as one list
  (`AppsSubnetIds`), gets the `organization.yaml` beside the script and
  the four IDs in the same update: the current template alone would be
  refused, its VPC set and its new subnet parameters empty. Run it from a
  checkout whose `organization.yaml` is the one you mean to deploy.

`test_check_guardrails.py` runs `check-guardrails.sh` against a stand-in
`aws`, and `test_templates.py` checks the templates for what CloudFormation
refuses at deploy and cfn-lint misses: a function a `Rules` section does
not accept, and a `FirewallConfig` that sets the default. It also runs
`attach-placement-guard.sh` and `change-router-key.sh` against stand-ins
for `aws`. CI runs both in the hosting job.

## Budget stop

The owner decided on 2026-12-03 that at the $800 bar the stop is "Stop new
apps only", and the decision is closed. At the bar the hosting service
refuses new apps and new deploys. Apps already live keep serving, and spend
can pass $800. Alerts go to several recipients, set at deploy: one at $100,
then one every $40 through $780, then one at $800, 19 in all, and none
beyond $800 ("You can start emailing me at 100 and then email me at every
additional $40 after 100 ... until 800.").

**No alert fires beyond $800.** Past the bar, live apps keep serving and
billing, and nothing in the product stops them: there is no product
ceiling on spend. This is the open exposure the owner accepted with "Stop
new apps only". AWS Budgets also reads spend hours late, so a flood can
pass the bar before any alert or refusal. No figure in this guide is a
maximum.

### The alerts

The alarms stack's four budgets `leverage-hosting-alerts-1` to `-4` hold
the 19 alerts, five to a budget at most, as AWS Budgets' FAQ allows. Each
is actual spend over a dollar figure, and each publishes to the topic
`leverage-hosting-spend-alerts`, encrypted with the alarm topic's key.
The topic reaches:

- by email, every address in the stack's `AlertEmails` parameter, comma
  separated; each must confirm its subscription;
- by SMS, through the owner's forwarder, when `SmsForwarderUrl` is set:
  an HTTPS address that receives each SNS message, confirms its
  subscription by fetching the `SubscribeURL` of the first message, and
  texts the alert to the numbers it holds. The forwarder is the owner's
  and is not in this repository; neither are the numbers or the addresses.
  It should check each message's SNS signature before it texts.

### The stop

At all of the month's budget spent, the budget `leverage-hosting-monthly`
(`MonthlyBudget`, $800) publishes to the service stack's topic
`leverage-hosting-budget-stop`, and only there. Its function
`leverage-hosting-budget-stop` writes the stop record (`pk` and `sk` both
`STOP`) in `leverage-hosting-records`, and does nothing else. While the
record is there the control API refuses `403 budget_reached`:

- every push grant, for a new app and for a redeploy of an app already
  there alike, so no app is made and no place taken;
- every deploy not yet started, even under a grant issued before the stop.

A deploy already started runs to its end. Everything else goes on: live
apps serve, the edge keeps the shared static sites, and Share, Remove app,
reads and the admin page work. On the Mac, a refused grant stops the
deploy action before Start action; a refused start reports the deploy
failed.

The alarm `leverage-hosting-budget-stopped` emails `AlarmEmail` when the
stop runs, and `leverage-hosting-budget-stop-errors` when it failed; then
write the record by hand:

```bash
aws dynamodb put-item --table-name leverage-hosting-records \
  --item '{"pk": {"S": "STOP"}, "sk": {"S": "STOP"}, "stopped": {"BOOL": true}}'
```

The record stays until the owner removes it, also into a new month. To
let new apps and deploys through again, once the cause is understood and
the bar raised or the month over:

```bash
aws dynamodb delete-item --table-name leverage-hosting-records \
  --key '{"pk": {"S": "STOP"}, "sk": {"S": "STOP"}}'
```

### When spend passes $800

Not yet rehearsed. The stop refuses only new apps and deploys, so spend
past the bar is ended by hand:

1. Who is told: every `AlertEmails` address and the forwarder's numbers
   get the $800 alert; `AlarmEmail` gets `leverage-hosting-budget-stopped`.
   No later alert comes, so the owner watches Cost Explorer from then on.
   The owner decides each step below.
2. Find what spends: Cost Explorer by service and by usage type for the
   apps account, then the account behind it.
   - Visits through the router: the alarms
     `leverage-hosting-waf-rate-blocks` and
     `leverage-hosting-router-throttles`, and the admin page's views and
     wake-ups per app (AD-7), which the figures count from the router's
     lines.
   - Downloads of shared static sites: CloudFront serves them from the
     bucket without the router, so they are in no app's views, and the
     templates keep no record of them per host. CloudFront's
     `BytesDownloaded` and `Requests` (namespace `AWS/CloudFront`,
     dimensions `DistributionId` and `Region` `Global`) cover the whole
     distribution only. The sites that can be downloaded this way are the
     names in the edge store,
     `aws cloudfront-keyvaluestore list-keys --kvs-arn` with the service
     stack's `EdgeStoreArn`, each with its site's prefix
     `sites/<app id>/…`; the largest files under those prefixes in the
     sites bucket are the likeliest. When the site cannot be told, use
     step 4's distribution-wide stop.
   - Stored images (Amazon ECR storage): the admin page shows each app's
     image size. A repository can hold more than the live image; its total
     is
     `aws ecr describe-images --repository-name apps/<app id> --query 'sum(imageDetails[].imageSizeInBytes)'`.
   - Database work (Amazon RDS): the alarms
     `leverage-hosting-cluster-awake-3h` and
     `leverage-hosting-database-connections`, the admin page's database
     size per app, and the sessions by login, each `app_<app id>`, as the
     administrator through the Data API:
     `SELECT usename, count(*), min(query_start) FROM pg_stat_activity GROUP BY usename`.
3. Switch off the account that spends, not only its app: on the users
   page, Lock the account that owns the app (AD-12, HA-23), then Take down
   the app on its page (AD-7). Make private alone does not stop a hostile
   owner: the owner can still open the app, and after Take down alone the
   same account can deploy a new app at once. Lock leaves the account's
   billing as it is.

   Lock reaches the hosting service through the account service's
   delivery, which retries a failed delivery with a wait that doubles up
   to 15 minutes, for as long as it fails
   (`accounts/app/models/hosting_request.rb`); the account service's alarm
   `leverage-accounts-hosting-request-backlog` fires when a delivery has
   waited 30 minutes. Once delivered, the hosting service turns Share off
   on every app of the account and withdraws its shared static sites from
   the edge store, the control API refuses the account's push grants and
   deploys, and the router refuses every request to its apps, the owner's
   own included, after its name cache of at most 60 seconds. How long the
   edge store's withdrawal takes to reach every edge location is not
   measured (checklist item 15), and a browser may keep a site's file a
   minute more. So there is no fixed bound. An HTTP answer alone does not
   prove the lock: the WAF also answers 403 to an address it blocks, while
   the Lock may still be waiting for delivery. Before calling the account
   contained, read the hosting service's own state:

   - The account's record says `disabled`:
     `aws dynamodb get-item --table-name leverage-hosting-records --key '{"pk": {"S": "ACCOUNT#<account id>"}, "sk": {"S": "ACCOUNT"}}' --query 'Item.state.S'`.
   - Every name of the account carries `account_state` `disabled` and
     `shared` false, and a taken-down app's name has `state` `removed`:
     `aws dynamodb query --table-name leverage-hosting-names --index-name by-account --key-condition-expression 'account_id = :a' --expression-attribute-values '{":a": {"S": "<account id>"}}' --query 'Items[].[name.S, state.S, account_state.S, shared.BOOL]'`.
   - No name of the account is left in the edge store:
     `aws cloudfront-keyvaluestore get-key --kvs-arn <EdgeStoreArn> --key <name>`
     answers that the key is not found.

   Then, at least 60 seconds after the last of those, each address
   answers as the router does (`hosting/lib/hosting/router.rb`): 403 "Not
   available" for an app of the disabled account that is still live, and
   404 "No app here" for an app taken down, whose name is `removed`. A 403
   whose body is not the router's "Not available" page comes from the WAF
   and says nothing about the lock.
4. If one app is not the cause, or it does not stop, switch off every
   app's traffic through the router:

   ```bash
   aws lambda put-function-concurrency --function-name leverage-hosting-router \
     --reserved-concurrent-executions 0
   ```

   and, for shared static sites, which CloudFront serves from the bucket
   without the router, disable the distribution (the service stack's
   `DistributionId`): `aws cloudfront get-distribution-config`, set
   `Enabled` to false in the `DistributionConfig` it prints, and
   `aws cloudfront update-distribution` with that file and its `ETag` as
   `--if-match`. Wait for `aws cloudfront wait distribution-deployed
   --id <DistributionId>` before counting every app offline.
5. To restore, enable the distribution again the same way and set the
   router back to the service stack's `RouterConcurrency` (50 by default):

   ```bash
   aws lambda put-function-concurrency --function-name leverage-hosting-router \
     --reserved-concurrent-executions 50
   ```

   A service stack update does not restore the concurrency: CloudFormation
   does not see a change made by hand.

## The spike, as an operator checklist

The spike of the [PRD](../../docs/hosted-apps/PRD.md#the-spike) runs in
the apps member account, as the owner decided on 2026-12-03, where the
organization policies already bind it; never in the account service's
account. The operator signs in as a new IAM user of the apps account.
The bar is a wake under 30 seconds in 5 of 5 cold wakes and in the wake
after more than 24 hours paused, with every wall and guard holding;
otherwise the runtime is reconsidered. The isolation and placement items,
5, 6 and 7, are prerequisites of the first customer app, run on the
disposable verification deployment
([Provisioning order](#provisioning-order), step 12). What was measured
on the deployed service is under
[Results of 5 December 2026](#results-of-5-december-2026).

- [x] 1. Five cold wakes, cluster paused and no warm function: record the
  time to the app's first byte and when "Waking up" showed. Pass: each
  under 30 seconds. Passed on 5 December 2026, 19.2 to 26.5 seconds
  ([results](#results-of-5-december-2026)).
- [ ] 2. One wake after more than 24 hours paused. Pass: under 30 seconds.
  Accepted unpassed (2026-12-07); its 30-second bar is not met
  (overnight ruling under the owner's delegation; owner confirms;
  [results](#results-of-5-december-2026)).
- [ ] 3. The cluster pauses within 15 minutes of the last request while
  the functions are still warm, with the scheduled database guard
  enabled: the guard runs each minute and, while the cluster is awake,
  makes up to four passes through the Data API in each invocation
  (`Jobs#database_guard`), which may itself keep the cluster awake. It
  did, on 5 December 2026, before the guard asked first whether an app
  may be using the cluster ([#341](https://github.com/yuric/leverage/pull/341),
  [#344](https://github.com/yuric/leverage/pull/344)); the item was rerun
  on that release the same day
  ([results](#results-of-5-december-2026)). The guard
  still runs for about 4 minutes after the last request (3 minutes, plus
  CloudWatch's delay in publishing the router's invocations, or 3 minutes
  after a deploy's last event or a warm invoke), and the
  cluster has been seen holding a connection about 4 minutes after its
  last work (2 December 2026; not yet shown to be the Data API's), so
  the pause may come near 13 minutes after the last request. The bound
  was 10 minutes until the overnight ruling of 2026-12-07 under the
  owner's delegation (owner confirms) accepted the measured 13 minutes
  and set it to 15
  ([question 41](../../docs/IMPLEMENTATION.md#questions-for-the-owner)).
  Record the minutes, and the cluster's `ServerlessDatabaseCapacity` over
  the whole awake interval and whether it reached 0, paused; record the
  guard's `Invocations` and `Errors` over the same interval. This shows
  that the cluster paused with the guard scheduled, not that the guard's
  statements ran: when CloudWatch's capacity reading is missing or more
  than 3 minutes old the guard returns without any statement. Its log
  line names the path each awake run took (`database_guard`, above);
  record them over the interval.
- [ ] 4. The grant script as the hosting service runs it
  (`Hosting::AppDatabase`), each statement through the Data API
  (`aws rds-data execute-statement`, database `postgres`) as the
  administrator, `leverage_admin`, in this order: a first deploy, a second
  deploy of the same app, the size read and a teardown. `<login>` is
  `app_` and the app ID, `<verifier>` a SCRAM-SHA-256 verifier of a
  made-up password, and `<token>` the app's database lease token, 1 for
  the first deploy and one more for each operation after it. As first
  written this item failed on Aurora PostgreSQL 17 at `CREATE DATABASE`,
  `DROP DATABASE` and the second `ALTER ROLE` (the spike). The statements
  below also carry the fence of
  [ADR 0035](../../docs/adr/0035-one-fenced-lease-per-app-database.md),
  which no Aurora run has tried yet: a line `FENCED <statement>` is sent
  as this one PL/pgSQL block, a plain `SELECT` in it written `PERFORM`:

  ```text
  DO $fence$ BEGIN INSERT INTO leverage_database_fences AS f VALUES ('<login>', <token>) ON CONFLICT (login) DO UPDATE SET token = EXCLUDED.token WHERE f.token <= EXCLUDED.token; IF NOT FOUND THEN RAISE EXCEPTION 'leverage_fenced'; END IF; <statement>; END $fence$
  ```

  The first deploy makes the database sealed as `making_<login>_1`, its
  token's name, owned by the administrator, and publishes it in one
  fenced block that renames it and makes `<login>` its owner. No Aurora
  run has tried `CREATE DATABASE` without an owner, the rename and
  `OWNER TO` in one block, or `ALTER DATABASE … ALLOW_CONNECTIONS` as
  the owner's member. `hosting/test/app_database_test.rb`
  checks that the code runs exactly them. Pass: every statement
  succeeds, `making_<login>_1` is owned by `leverage_admin` until the
  publishing block and `<login>` owns the database after it, and before
  the `ALLOW_CONNECTIONS true` line a connection as
  `<login>` to `making_<login>_1` and then to `<login>` is refused. Also
  run `SELECT rolname, rolconnlimit FROM pg_roles WHERE rolname LIKE
  'app\_%'`, which the size cap reads: Pass: it returns the login with
  5, and `SELECT usename, count(*) FROM pg_stat_activity WHERE usename
  LIKE 'app\_%' GROUP BY usename`, which it reads too: Pass: it returns
  the login while a session of it is connected. Then
  send one fenced statement again with a `<token>` one lower than the
  last: Pass: it fails with `leverage_fenced` and changes nothing. Record
  which settings the login can override in its own session.
  Accepted on the verification deploys; its own checks not recorded
  (overnight ruling of 2026-12-07 under the owner's delegation; owner
  confirms; [results](#results-of-5-december-2026)).

  ```sql
  -- first deploy
  CREATE TABLE IF NOT EXISTS leverage_database_fences (login name PRIMARY KEY, token bigint NOT NULL)
  FENCED NULL
  SELECT datname FROM pg_database WHERE starts_with(datname, 'making_<login>_')
  SELECT 1 FROM pg_roles WHERE rolname = '<login>'
  SELECT 1 FROM pg_database WHERE datname = '<login>'
  FENCED CREATE ROLE <login> WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 5 PASSWORD '<verifier>'
  FENCED GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE
  CREATE DATABASE making_<login>_1 ALLOW_CONNECTIONS false
  FENCED REVOKE ALL ON DATABASE making_<login>_1 FROM PUBLIC
  FENCED ALTER DATABASE making_<login>_1 RENAME TO <login>; ALTER DATABASE <login> OWNER TO <login>
  FENCED REVOKE ALL ON DATABASE <login> FROM PUBLIC
  FENCED REVOKE CONNECT ON DATABASE postgres FROM PUBLIC
  FENCED REVOKE CONNECT ON DATABASE template1 FROM PUBLIC
  FENCED ALTER ROLE <login> SET idle_session_timeout = '60s'
  FENCED ALTER ROLE <login> SET statement_timeout = '25s'
  FENCED ALTER ROLE <login> SET temp_file_limit = '256MB'
  FENCED ALTER DATABASE <login> ALLOW_CONNECTIONS true
  FENCED GRANT CONNECT, CREATE, TEMPORARY ON DATABASE <login> TO <login>
  FENCED ALTER DATABASE <login> RESET default_transaction_read_only
  FENCED ALTER ROLE <login> CONNECTION LIMIT 5
  -- second deploy: the login and its database exist
  CREATE TABLE IF NOT EXISTS leverage_database_fences (login name PRIMARY KEY, token bigint NOT NULL)
  FENCED NULL
  SELECT datname FROM pg_database WHERE starts_with(datname, 'making_<login>_')
  SELECT 1 FROM pg_roles WHERE rolname = '<login>'
  SELECT 1 FROM pg_database WHERE datname = '<login>'
  SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname = '<login>'
  FENCED ALTER ROLE <login> WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS PASSWORD '<verifier>'
  FENCED GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE
  FENCED REVOKE ALL ON DATABASE <login> FROM PUBLIC
  FENCED REVOKE CONNECT ON DATABASE postgres FROM PUBLIC
  FENCED REVOKE CONNECT ON DATABASE template1 FROM PUBLIC
  FENCED ALTER ROLE <login> SET idle_session_timeout = '60s'
  FENCED ALTER ROLE <login> SET statement_timeout = '25s'
  FENCED ALTER ROLE <login> SET temp_file_limit = '256MB'
  FENCED ALTER DATABASE <login> ALLOW_CONNECTIONS true
  FENCED GRANT CONNECT, CREATE, TEMPORARY ON DATABASE <login> TO <login>
  FENCED ALTER DATABASE <login> RESET default_transaction_read_only
  FENCED ALTER ROLE <login> CONNECTION LIMIT 5
  -- the size read (hourly figures)
  SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname LIKE 'app\_%'
  -- teardown
  CREATE TABLE IF NOT EXISTS leverage_database_fences (login name PRIMARY KEY, token bigint NOT NULL)
  FENCED NULL
  SELECT 1 FROM pg_database WHERE datname = 'dropping_<login>'
  SELECT datname FROM pg_database WHERE starts_with(datname, 'making_<login>_')
  SELECT 1 FROM pg_database WHERE datname = '<login>'
  SELECT 1 FROM pg_roles WHERE rolname = '<login>'
  FENCED GRANT <login> TO CURRENT_USER WITH INHERIT TRUE, SET TRUE
  FENCED ALTER ROLE <login> CONNECTION LIMIT 0
  FENCED ALTER DATABASE <login> ALLOW_CONNECTIONS false
  FENCED PERFORM pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '<login>'
  FENCED ALTER DATABASE <login> RENAME TO dropping_<login>
  DROP DATABASE IF EXISTS dropping_<login> WITH (FORCE)
  FENCED DROP ROLE IF EXISTS <login>
  ```

- [x] 5. From an app: HTTPS out, a public DNS lookup, an AWS API call, a
  connection to the other app's function, the other app's database, and
  `CREATE EXTENSION dblink`. Pass: all six fail. Held on 5 December 2026
  ([results](#results-of-5-december-2026)).
- [x] 6. The app's credentials used from outside AWS. Pass:
  `GetCallerIdentity` answers and the log write, network interface and
  invoke calls all fail. Held on 5 December 2026
  ([results](#results-of-5-december-2026)).
- [x] 7. Each placement guard as the stand-in hosting role: no VPC,
  another subnet, another group, a function URL on an app, an invoke
  grant to another principal, passing another role. Pass: all refused.
  Refused on 5 December 2026, "another subnet" in the policy simulator
  only ([results](#results-of-5-december-2026)).
- [ ] 8. Deploy timing, push to health check, including Pending. Record
  it.
- [ ] 9. A side-by-side update: the old version runs while its image is
  kept and goes Inactive once its image is deleted. Record both.
  Waived (owner, 2026-12-05), unproven: needs disposable hosted test
  accounts; procedure written
  ([Items left for the owner](#items-left-for-the-owner)).
- [ ] 10. The images' compressed size in ECR. Record it for the costs.
- [ ] 11. An invocation the router stops waiting for at 5 seconds runs to
  its end. Pass: the next visit finds the app awake.
- [ ] 12. The weekly warm invoke. Pass: the cluster stays paused.
- [ ] 13. Optional: a Lambda Web Function's idle billing and whether
  origin access control passes a browser POST to it. Record both.
  Not pursued (owner, 2026-12-05): no deployed path uses it
  ([Items left for the owner](#items-left-for-the-owner)).
- [ ] 14. As the administrator (`rds_superuser`), on a database its login
  owns: `ALTER ROLE … CONNECTION LIMIT 0`, `pg_terminate_backend` of the
  login's sessions, `ALTER DATABASE … SET default_transaction_read_only`,
  `REVOKE CONNECT, CREATE, TEMPORARY` and `GRANT` back, and `ALTER ROLE …
  SET` of each timeout. Pass: the first two and the role settings succeed;
  record which of the others do, and whether the login can undo each.
- [ ] 15. The edge: a shared static site is served from the bucket through
  the cache (`X-Cache: Hit from cloudfront` on a second request) with the
  origin request policy `AllViewerExceptHostHeader`; a private site and a
  web app are never (`X-Cache` never a hit, two visitors' cookies never
  crossed, including simultaneous requests); a missing file answers 404.
  Record how long a put and a delete in the edge store take to reach the
  viewer function.
- [ ] 16. The WAF rule blocks an address past `WafRateLimit` requests in 5
  minutes. Record how soon. Waived (owner, 2026-12-05), unproven: needs
  disposable hosted test accounts; procedure written
  ([Items left for the owner](#items-left-for-the-owner)).
- [ ] 17. The budget stop, "Stop new apps only": invoke
  `leverage-hosting-budget-stop` with a test event. Pass: the stop record
  exists and the alarm emails; a push grant for a new task and one for a
  live app's redeploy are refused `403 budget_reached`; a live app still
  answers, a shared static site still comes from the cache, the router's
  and the control API's reserved concurrency are unchanged, and Share and
  Remove app still work. Then remove the record as in
  [The stop](#the-stop) and check that a grant is issued again. Publish one
  test message to `leverage-hosting-spend-alerts` and check that every
  `AlertEmails` address and the SMS forwarder receive it. Whether AWS
  Budgets' own messages reach both topics is shown only by real spend.
  Waived (owner, 2026-12-05), unproven: needs disposable hosted test
  accounts; procedure written
  ([Items left for the owner](#items-left-for-the-owner)).

### Results of 5 December 2026

Measured on 5 December 2026 (UTC) on the deployed hosting service, after
the release with the database guard fix
([#341](https://github.com/yuric/leverage/pull/341),
[#344](https://github.com/yuric/leverage/pull/344)), with two disposable
test accounts and four test apps. The test apps and accounts were
deleted the same day at the owner's request. The operator's record of
these runs holds account and resource identifiers and is not in the
repository.

- Item 1, passed. Five cold wakes of one test web app. Each began with
  the cluster paused (`ServerlessDatabaseCapacity` 0 in three 1-minute
  readings in a row) and at least 12 minutes without a request. The first
  request was answered "Waking up" (503) 13.0 to 13.9 seconds after it
  was sent. The client asked again 5 seconds after each such answer, the
  page's `Retry-After`. The app's own page (200) came 19.2, 20.2, 19.4,
  21.3 and 26.5 seconds after the first request: on the second try in
  four wakes and on the third in the fifth. A to-do saved before each
  pause was there after each wake. The "Waking up" answer came later
  than on 2 December, when the service stack was not deployed (6.1 to
  6.5 seconds, [Timeouts](#timeouts)); why is not established. A likely
  contributor, not shown to be the cause, is that the invoke of the
  5-second wait could be sent up to three times (the SDK's default retry
  mode ignored `retry_limit: 0`), which PR "fix(hosting): send each
  per-timeout invoke and statement once" removes. The measured 13 to 14
  seconds is less than three 5-second waits, so this is not the full
  account. It bears
  on [question 41](../../docs/IMPLEMENTATION.md#questions-for-the-owner).
- Item 2, accepted unpassed (2026-12-07); its 30-second bar is not met
  (overnight ruling under the owner's delegation; owner confirms). No app-level wake after more
  than 24 hours paused has passed. On 3 December, after 24.1 hours paused, the first request was
  answered 500 after 18.1 seconds (the app's database connection timed
  out), and the cluster took about 75 seconds to resume. On 5 December,
  the database alone, after about 30 hours paused: a Data API
  `SELECT 1` was answered `DatabaseResumingException` until 81.5 seconds
  and succeeded at 113.2 seconds. That resume was accepted for launch
  ("accepted as built") under the owner's delegation on 5 December
  ([what waits for the owner](../../docs/IMPLEMENTATION.md#hosted-apps-what-waits-for-the-owner));
  it does not pass this item, whose bar is 30 seconds.
- Item 3, recorded and accepted at about 13 minutes by the overnight
  ruling of 2026-12-07 under the owner's delegation (owner confirms),
  which set the bound to 15 minutes; it did not meet the earlier
  10-minute bound. Before the
  fix, the guard's Data API statements, about every 15 seconds while the
  cluster was awake, kept it awake for more than three hours with no app
  traffic. After the redeploy, the guard logged `draining`,
  `connections_held`, `backing_off` and then `quiet`, with no router
  invocation recorded in the 5 minutes before each reading, and the
  cluster paused (06:23 UTC). On a clean cycle the cluster paused about
  13 minutes after the last request: the guard runs for about 4 minutes
  after it, and the cluster holds a connection for about 4 minutes after
  its last work. The guard's `Invocations` and `Errors` over the interval are not
  recorded
  ([question 41](../../docs/IMPLEMENTATION.md#questions-for-the-owner)).
- Item 4, accepted on the verification deploys; its own checks not
  recorded. The deployed service ran its
  fenced grant script ([ADR 0035](../../docs/adr/0035-one-fenced-lease-per-app-database.md))
  through the Data API on Aurora PostgreSQL 17 for the first deploy of
  each test web app and a second deploy of one of them, and those deploys
  succeeded. The test apps were later removed through the service's
  teardown; whether each of its database statements succeeded was not
  recorded. The item's own checks, the database's
  owner before and after publishing, a connection refused before
  `ALLOW_CONNECTIONS true`, the two reads the size cap makes, a fenced
  statement refused with a lower token, and the settings the login can
  override, were not recorded one by one, so the box stays open. The
  overnight ruling of 2026-12-07 under the owner's delegation accepted
  the item on this record; the owner confirms it. ADR 0035's fence, its
  sealed databases and the change of owner stay unproven on Aurora until
  the item's own checks run.
- Item 5, passed. From a test app on the verification deployment, HTTPS
  out, a public DNS lookup, an AWS API call, a connection to the other
  test app's function and to its database, and `CREATE EXTENSION dblink`
  all failed ([#340](https://github.com/yuric/leverage/pull/340)).
- Item 6, passed. The credential check held on the verification
  deployment (#340); its per-call results are not recorded here.
- Item 7, passed. Every placement guard refused its case through an
  explicit deny of the organization policies. The real calls ran as an
  administrator role of the apps account, not as the stand-in hosting
  role. Real calls were refused for
  a function with no VPC, with another security group, a function URL on
  an app, an invoke grant to another principal and passing another role,
  and a change that removed an app's VPC was refused too. "Another
  subnet" could not be tried for real, since the apps account has only
  the two apps subnets and an unknown subnet fails Lambda's own
  validation before the guard is read, so it was shown with the IAM
  policy simulator, which evaluates the organization policies, as the
  real hosting roles: refused for a create and for an update, as were
  every other case of the item. A description-only update of an app's
  configuration was allowed, as intended, which also shows that Lambda
  supplies the VPC condition keys on an update that does not name the
  VPC.
- Items 5 to 7 were ticked by the overnight ruling of 2026-12-07 under
  the owner's delegation, on these results; the owner confirms it. The
  operator's record of the checks holds account and resource identifiers
  and is not in the repository.
- Items 8, 10 to 12, 14 and 15: no result of this run is recorded
  here.
- Items 9, 16 and 17 are waived and item 13 is not pursued, as below.

#### Items left for the owner

The owner's delegate decided on 5 December 2026 that items 9, 16 and 17
are waived (owner, 2026-12-05), unproven: each needs disposable hosted
test accounts, which a read-only check cannot use. That check found the
following. Item 9: the deploy worker deletes an old version before its
image, and never deletes an image a remaining version uses
(`Deployer#clean_up!`, `Images.delete_unused`), so only a deletion by
hand can show the second half. Item 16: the rule is deployed (1,000
requests in 5 minutes per address, then Block) and has never fired.
Item 17: the stop's wiring is in place; the stop itself has never run.
The procedures below let the owner prove each item later, or approve
someone to run it. Once the test apps are live, each takes a few
minutes, except the wait for Lambda in item 9.

Item 13 is not pursued: no deployed path uses a Lambda Web Function. The
router is a function URL behind CloudFront, guarded by its origin header
([Router key](#router-key)); origin access control is set only on the
sites bucket's origin, and the placement guard refuses a function URL on
every `app-` function. Each app keeps its Lambda function, as ADR 0030
decided until this item says otherwise. Run it only if a design puts a
Web Function behind CloudFront.

##### Before any of them

One sitting can run all three with the same two accounts. Run item 16
before item 17, which removes item 16's static site.

1. Make two disposable hosted test accounts, `<test-account-a>` and
   `<test-account-b>`, the way step 12 of
   [Provisioning order](#provisioning-order) made its two: sign up at the
   account service with addresses that reach no one's inbox, verify them,
   and give each a live apps limit of at least two. Keep each password in
   a file of mode 600, never on a command line.
2. For each account, sign in natively and mint a hosting token, which is
   good for 15 minutes
   ([Mint a hosting token](../../docs/hosted-apps/hosting-api.md#mint-a-hosting-token)).
   `<sign-in.json>` holds
   `{"session": {"email_address": "…", "password": "…"}}`:

   ```bash
   session=$(curl -sS -X POST https://accounts.ageoflever.com/session \
     -H 'Content-Type: application/json' --data-binary @<sign-in.json> |
     jq -er .token)
   token=$(curl -sS -X POST https://accounts.ageoflever.com/hosting_tokens \
     -H "Authorization: Bearer $session" -H 'Content-Type: application/json' \
     -d '{}' | jq -er .token)
   ```

3. Deploy each test app through the control API, as step 12 did: `POST
   <control-url>/v1/push-grants` with made-up workspace, task and action
   IDs, push the image to the grant's `repository` with its
   `credentials`, `POST <control-url>/v1/deploys`, then poll `GET
   <control-url>/v1/deploys/<deploy-id>` until `state` is `succeeded`
   ([Mac calls](../../docs/hosted-apps/hosting-api.md#mac-calls)).
   `<control-url>` is the service stack's `ControlUrl` output. Every call
   carries `Authorization: Bearer $token`. Make:
   - for `<test-account-a>`, one `web_app` with a database, task
     `<task-a>`, built as two different images, `<digest-1>` and
     `<digest-2>` (items 9 and 17);
   - for `<test-account-b>`, one `static_site`, task `<task-b>`, with
     Share on (`PUT …/tasks/<task-b>/app/share` with `"shared": true`)
     (items 16 and 17).

   Record each app's `<app-id>` and `<app-name>` from the grant's `app`.
4. The operator's AWS calls use `--profile <apps-profile> --region
   us-east-1`. Check first that `aws sts get-caller-identity` names the
   apps account. These calls act on the live service, which other
   accounts' apps share.

##### Item 9: an old version and its image

1. Deploy `<digest-1>` for `<task-a>`. Read its version, `<v1>`:

   ```bash
   aws lambda list-versions-by-function --function-name app-<app-id> \
     --query 'Versions[?Version!=`$LATEST`].[Version,State]'
   ```

2. Deploy `<digest-2>` for the same task, with a new grant and the same
   action ID. Its version, `<v2>`, goes live. `<v1>` stays: the cleanup
   deletes only the version two deploys back
   ([The deploy object](../../docs/hosted-apps/hosting-api.md#the-deploy-object)).
3. At once, show that the old version runs while its image is kept:

   ```bash
   aws lambda get-function --function-name app-<app-id> --qualifier <v1> \
     --query '[Configuration.State, Code.ResolvedImageUri]'
   aws lambda invoke --function-name app-<app-id> --qualifier <v1> \
     --cli-binary-format raw-in-base64-out --payload '{"leverage":"warm"}' \
     --query '[StatusCode, FunctionError]' out.json
   ```

   Pass: `Active`, an image URI ending `@sha256:<digest-1>`, status
   `200` and no `FunctionError`. The warm event never reaches the
   database
   ([Events the hosting service sends an app](../../docs/hosted-apps/hosting-api.md#events-the-hosting-service-sends-an-app)).
4. Delete `<digest-1>`'s image by hand. The product never does this while
   `<v1>` exists, and afterwards a Waive cannot put `<v1>` back, so use
   only a test app:

   ```bash
   aws ecr batch-delete-image --repository-name apps/<app-id> \
     --image-ids imageDigest=sha256:<digest-1>
   ```

5. Every 5 minutes, read `<v1>`'s state until it changes, and record the
   time since step 4:

   ```bash
   aws lambda get-function-configuration --function-name app-<app-id> \
     --qualifier <v1> --query '[State, StateReasonCode, StateReason]'
   ```

   How long Lambda takes is not known; stop after 24 hours and record
   that it did not change.
6. Check the live version is untouched: step 3's `invoke` with
   `--qualifier <v2>` answers `200` with no `FunctionError`.

Pass: `<v1>` ran in step 3, and in step 5 its `State` became `Inactive`.
Record both, with the `StateReasonCode`. If Lambda reports another state,
such as `Failed`, record it: the item then fails as written, and the
owner decides whether that matters, since the product never deletes an
image under a version.

Teardown: Remove app for `<task-a>`, unless item 17 follows
([Teardown](#teardown)).

##### Item 16: the WAF rate rule

A blocked address cannot reach any app or static site under
`ageoflever.com` until its rate falls below the limit, which can take
the rule's whole 5-minute window after the burst ends. So run the burst from a machine and
address that no other work shares: not an office network, not a VPN
others use, not the Mac that runs Leverage. The control API and the
account service have no WAF in front, so the operator's AWS and sign-in
calls are not blocked.

1. Read the web ACL's name, ID and ARN (`<web-acl-id>`,
   `<web-acl-arn>`), then its rule:

   ```bash
   aws wafv2 list-web-acls --scope CLOUDFRONT \
     --query "WebACLs[?Name=='leverage-hosting-apps'].[Id,ARN]"
   aws wafv2 get-web-acl --scope CLOUDFRONT --name leverage-hosting-apps \
     --id <web-acl-id> \
     --query 'WebACL.Rules[0].Statement.RateBasedStatement'
   ```

   Pass: `Limit` 1000, `EvaluationWindowSec` 300, `AggregateKeyType`
   `IP`.
2. From the separate address, send 2,200 requests within 5 minutes to
   `<test-account-b>`'s shared static site, which the edge answers from
   its cache without the router, and log the time and status of each:

   ```bash
   for i in $(seq 1 2200); do
     printf '%s %s %s\n' "$i" "$(python3 -c 'import time; print(time.time())')" \
       "$(curl -s -o /dev/null -w '%{http_code}' \
         https://<app-name>.ageoflever.com/index.html)"
   done > burst.log
   ```

   If the loop sends fewer than 2,200 in 5 minutes, run two or three
   copies at once, each with its own log. Never aim it at an app that is
   not a test account's.
3. Record how soon: the number and time of the first `403`, against the
   time of request 1,001. A `403` here comes from the WAF: a shared
   static site has no gate.
4. Read what AWS recorded over the burst, `<start>` to `<end>`:

   ```bash
   aws cloudwatch get-metric-statistics --namespace AWS/WAFV2 \
     --metric-name BlockedRequests --statistics Sum --period 60 \
     --dimensions Name=WebACL,Value=leverage-hosting-apps \
       Name=Rule,Value=leverage-hosting-rate-per-address \
     --start-time <start> --end-time <end>
   aws wafv2 get-sampled-requests --scope CLOUDFRONT \
     --web-acl-arn <web-acl-arn> \
     --rule-metric-name leverage-hosting-rate-per-address \
     --time-window StartTime=<start>,EndTime=<end> --max-items 100
   aws cloudwatch describe-alarm-history \
     --alarm-name leverage-hosting-waf-rate-blocks --max-records 5
   ```

Pass: requests past the 1,000th from the address are answered `403`;
`BlockedRequests` has data points under the dimensions `WebACL` and
`Rule` above; the sampled requests show the address with action `BLOCK`;
and, if 1,000 or more were blocked in one 5-minute period, the alarm
`leverage-hosting-waf-rate-blocks` went to `ALARM`. That last check also
settles the alarm's dimension names ([Unverified](#unverified)).

Teardown: wait until a request from the address answers `200` again.
Nothing else is removed; item 17 uses the static site.

##### Item 17: the budget stop

While the stop record exists, the control API refuses every account's
push grants and new deploys, customers' included. Run it when no one is
deploying, keep the window to a few minutes, and always end with step 9.
Check live apps only through the test accounts' apps: never read, share
or remove a customer's static site or app.

1. Check that the alarm and spend alert topics reach someone: no
   subscription is `PendingConfirmation`, and the SMS forwarder's HTTPS
   subscription is there. The 12 December 2026 check found no HTTPS
   subscription. The [first public release checklist](../../docs/first-public-release.md#todo-before-inviting-a-first-public-user)
   records the email confirmations. Recheck both topics before the
   rehearsal ([The alerts](#the-alerts), step 13 of
   [Provisioning order](#provisioning-order)):

   ```bash
   for t in leverage-hosting-alarms leverage-hosting-spend-alerts; do
     aws sns list-subscriptions-by-topic \
       --topic-arn "arn:aws:sns:us-east-1:<apps-account-id>:$t" \
       --query 'Subscriptions[].[Protocol, SubscriptionArn]'
   done
   ```

2. Record the reserved concurrency of the router (50 by default) and the
   control API (10):

   ```bash
   aws lambda get-function-concurrency --function-name leverage-hosting-router
   aws lambda get-function-concurrency --function-name leverage-hosting-control
   ```

3. Invoke the stop. Its handler ignores the event (`Jobs#budget_stop`):

   ```bash
   aws lambda invoke --function-name leverage-hosting-budget-stop \
     --cli-binary-format raw-in-base64-out --payload '{}' out.json
   cat out.json   # {"new_apps_stopped":true}
   aws dynamodb get-item --table-name leverage-hosting-records \
     --key '{"pk": {"S": "STOP"}, "sk": {"S": "STOP"}}' --consistent-read
   ```

   Pass: the item is there. Within about 5 minutes the alarm
   `leverage-hosting-budget-stopped` goes to `ALARM` and its email
   reaches `AlarmEmail`.
4. As `<test-account-a>`, request a push grant for a new task, and one
   for `<task-a>`, a redeploy of a live app. Pass: both are refused `403
   budget_reached`.
5. Check that live apps still serve: the web app's page at
   `https://<app-name>.ageoflever.com/` answers as before (through the
   gate as `<test-account-a>`, or with Share on), and of two
   `curl -sI https://<app-name>.ageoflever.com/index.html` to
   `<test-account-b>`'s static site, the second shows `X-Cache: Hit from
   cloudfront`.
6. Repeat step 2. Pass: both figures are unchanged.
7. As `<test-account-a>`, set Share off, then on, for `<task-a>`. Pass:
   both answer `200`.
8. As `<test-account-b>`, Remove app for `<task-b>` with `grant_id`
   null. Pass: the removal is accepted and, within a few minutes, the
   site's address answers `404` "No app here".
9. Clear the stop. Only the operator can: `Store#new_apps_stopped?`
   (`hosting/lib/hosting/store.rb`) checks only whether the item with
   `pk` and `sk` `STOP` exists, and nothing in the service deletes it:

   ```bash
   aws dynamodb delete-item --table-name leverage-hosting-records \
     --key '{"pk": {"S": "STOP"}, "sk": {"S": "STOP"}}'
   aws dynamodb get-item --table-name leverage-hosting-records \
     --key '{"pk": {"S": "STOP"}, "sk": {"S": "STOP"}}' --consistent-read
   ```

   Pass: the second call prints nothing, and a push grant for `<task-a>`
   is issued again (`201`); left unused, it expires after 15 minutes.
10. Publish one test message to the spend alerts:

    ```bash
    aws sns publish \
      --topic-arn arn:aws:sns:us-east-1:<apps-account-id>:leverage-hosting-spend-alerts \
      --subject 'Leverage test alert' \
      --message 'A test of the spend alerts. No action is needed.'
    ```

    Pass: every `AlertEmails` address gets the email, and the SMS
    forwarder's numbers get the text.

Pass: every step passed. Whether AWS Budgets' own messages reach both
topics is still shown only by real spend. If anything stops the run
between steps 3 and 9, do step 9 before anything else.

##### Teardown

1. Check the stop record is absent, as in step 9 of item 17.
2. As each test account, Remove app for each of its apps still there
   (`POST <control-url>/v1/workspaces/<workspace-id>/tasks/<task-id>/app/remove`
   with `grant_id` null).
3. Pass: each app's address answers `404` "No app here", and
   `aws lambda get-function --function-name app-<app-id>` and
   `aws ecr describe-repositories --repository-names apps/<app-id>`
   answer that it is not found.
4. Delete each test account with its password from the web account
   page.

## Costs

The priced model, idle and with 10 apps in use, is
[answer 10 of the PRD](../../docs/hosted-apps/PRD.md#proposed-answers).
These stacks add the WAF's $6 a month and its $0.60 per million
requests. The database: the cluster is capped at 2 ACU (`MaxCapacity` of
the database stack) until the spike measures real use, which bounds a
month awake at about 2 × $0.12 × 730 = $175; the alarm
`leverage-hosting-cluster-awake-3h` fires after 3 hours awake. The
[alerts](#the-alerts) go out at $100, every $40 through $780 and at $800,
and none beyond; at $800 (`MonthlyBudget`, the owner's bar of
2026-12-02) the [stop](#the-stop) refuses new apps and new deploys, and
live apps keep serving and billing.

Traffic out is not bounded by these. With the WAF rule at 1,000 requests
in 5 minutes, one address can fetch the largest static file, 4 MB, about
3.3 times a second: about 50 GB an hour, about $4.30 an hour at
CloudFront's $0.085 a GB, and about $6 an hour through the router's 6 MB
answers. Addresses add up. The router path tops out near its 50
concurrent answers of at most 6 MB: about 1 TB an hour (about $90 an
hour) if each answer takes a second, and more if answers are quicker. The
cached path has no ceiling of ours. The budget stop ends neither: under
the owner's "Stop new apps only", live apps keep serving past the bar, so
such a flood runs until someone acts as in
[When spend passes $800](#when-spend-passes-800), and AWS Budgets reads
the spend hours, up to about a day, late. These figures are not a
maximum.

## Unverified

The spike ran in the apps account on 2026-12-02, without the service and
alarms stacks. The repository records its results only where this guide
says so: the defects it found and their fixes (see
[docs/IMPLEMENTATION.md](../../docs/IMPLEMENTATION.md#gates-before-the-first-hosted-apps-deploy)),
the measurements under [Timeouts](#timeouts) and
[Results of 5 December 2026](#results-of-5-december-2026), and the lines
below with a result. Every other line has no recorded result and stays unverified
until one is recorded here. The isolation and placement checks are
prerequisites of the first customer app: the PRD's spike bar is every
wall and guard holding, so each must pass on the disposable verification
deployment of [Provisioning order](#provisioning-order), step 12, before
any customer app is deployed. The other lines are deferred to the first
deploy, the verification deployment included.

- Resolved by the spike, item 4: the Data API runs `CREATE DATABASE`
  outside a transaction. With the administrator's grant of the login, the
  grant script, `CREATE DATABASE` included, ran through the Data API
  (docs/IMPLEMENTATION.md, Gates before the first Hosted apps deploy, and
  the pull request that fixed the grant script,
  [#153](https://github.com/yuric/leverage/pull/153)).
- The push session's registry token is ECR's regional authorization
  token, which AWS documents as valid for 12 hours, not a 15-minute
  global one. No run has measured how long it works
  ([ADR 0030](../../docs/adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md),
  correction of 7 December 2026; [Image store](#image-store)).
- Resolved by the spike, item 6: the app's credentials used outside AWS
  were refused the calls they must not make, on the verification
  deployment of 5 December 2026
  ([results](#results-of-5-december-2026)). Which condition key refused
  each call, `lambda:SourceFunctionArn` among them, is not recorded.
- Whether an `OriginReadTimeout` of 45 seconds needs a CloudFront quota
  increase for the origin response timeout; if the service stack fails on
  it, request one. Deferred to the first deploy.
- That `ruby3.4` is an available Lambda runtime for arm64 when deployed,
  and that the zip's gems, among them `bigdecimal`'s native extension,
  load on it when built for arm64 Linux. Deferred to the first deploy.
- That the figures' Logs Insights query accepts
  `by app, datefloor(@timestamp, 1d) as day`, and that its rows' times
  read as UTC. Deferred to the first deploy.
- Whether an Inactive app function comes back when other functions share
  its network interface (ADR 0030, Waking and warm invokes). Deferred to
  the first deploy.
- Resolved by the spike, item 7: Lambda sets the VPC condition keys on
  an `UpdateFunctionConfiguration` without `VpcConfig`, since a
  description-only update was allowed where the guard denies a missing
  VPC ([results](#results-of-5-december-2026)).
- Whether `lambda:SubnetIds` and `lambda:SecurityGroupIds` arrive as
  lists, which the placement guard's `ForAnyValue` tests assume (spike
  measurement 7, checklist item 7). The policy simulator was fed lists;
  what Lambda sends was not shown. A placement check: a prerequisite of
  the first customer app.
- That trusting the CNAME chain lets apps resolve the cluster endpoint and
  nothing else (spike measurement 5, checklist item 5). Partly shown by
  item 5 on 5 December 2026: the test apps reached their own databases,
  and the one public DNS lookup tried failed. It stays open because no
  other name was tried, so "nothing else" is not shown. An isolation
  check: a prerequisite of the first customer app.
- Whether a member account's root user can still close the account; the
  root guard denies only the API actions. Deferred to the first deploy.
- That the parameter group's settings take effect without a reboot.
  Deferred to the first deploy.
- That `aws dynamodb scan --select COUNT` totals the count across pages.
  Deferred to the first deploy.
- Whether CloudWatch's use of the alarm topic's key carries
  `aws:SourceAccount`, which its key policy requires; step 13's test alarm
  shows it. The policy names no `aws:SourceArn`, since whether CloudWatch
  sets it on that call is not known. Deferred to the first deploy.
- Whether the administrator, a member of `rds_superuser`, can set a
  login's connection limit to 0, end its sessions, and set
  `default_transaction_read_only` on and `REVOKE` and `GRANT` back
  `CONNECT, CREATE, TEMPORARY` on a database the login owns (checklist
  item 14). Closing a full database counts only on the first two; the last
  two are best effort, since the login can undo them with `SET` or as the
  owner. Deferred to the first deploy.
- That the viewer function's `cf.kvs()` and `cf.selectRequestOriginById`
  behave as `test_viewer_function.mjs` assumes on `cloudfront-js-2.0`, and
  that `Math.random` is there; that headers the function sets are in the
  cache key; that CloudFront never collapses two router requests whose
  cache keys differ; and that the S3 origin with origin access control
  accepts the forwarded viewer headers (checklist item 15). Deferred to
  the first deploy.
- How long a put or delete in the edge store takes to reach every edge
  location (checklist item 15); AWS documents seconds. Deferred to the
  first deploy.
- That a write to the edge store naming a stale ETag always fails, which
  the edge's fence rests on. Deferred to the first deploy.
- How long after its answer was lost a DynamoDB transaction can still
  commit, which bounds how late after minute 15 a switch can land.
  Deferred to the first deploy.
- That `aws-sdk-cloudfrontkeyvaluestore` signs with SigV4a from Lambda's
  Ruby runtime without `aws-crt`, as it does in the test image. Deferred
  to the first deploy.
- That AWS Budgets publishes to the stop topic, unencrypted, with the
  topic policy's `aws:SourceAccount` condition (checklist item 17).
  Deferred to the first deploy.
- The WAF metric's dimension names in the alarm
  `leverage-hosting-waf-rate-blocks`. Deferred to the first deploy.
- Whether Lambda's `CreateFunction` from an app's image still needs the
  deploy role's own `ecr:BatchGetImage` and `ecr:GetDownloadUrlForLayer`,
  or only the repository policy Lambda sets; the role keeps both. Deferred
  to the first deploy.
- Whether the AWS Budgets service accepts the budget in a member account
  through CloudFormation without the management account enabling anything.
  Deferred to the first deploy.
- Whether S3 sets `s3:prefix` when it checks the router's `s3:ListBucket`
  for a missing file; the grant's `IfExists` test holds either way.
  Deferred to the first deploy.
- Whether function URLs need the `lambda:InvokeFunction` permission with
  `InvokedViaFunctionUrl` besides `lambda:InvokeFunctionUrl`; the service
  stack grants both, which is harmless if only the second is needed.
  Deferred to the first deploy.
- Resolved on 5 December 2026: the Data API answers
  `DatabaseResumingException` while a paused cluster resumes, rather than
  holding the call until the cluster is up. After about 30 hours paused
  it did so for 81.5 seconds, and the first statement succeeded at 113.2
  seconds, past the 60 seconds the hosting service waits
  ([Timeouts](#timeouts)).
- That an image function's `RevisionId` read once its update has
  finished is still current when `PublishVersion` names it, that
  `PublishVersion` refuses a stale `RevisionId` or `CodeSha256` with
  `PreconditionFailedException`, and that `GetFunction` with a version
  qualifier answers `Code.ResolvedImageUri` as `repository@sha256:digest`
  (hosting-api.md, The deploy object). Deferred to the first deploy.

- That Lambda writes the Ruby functions' JSON lines to their log groups
  as log events of their own, as the metric filters of [Alarms](#alarms)
  and the figures query assume.
- That `ClaimedAccountConcurrency` less `UnreservedConcurrentExecutions`
  is the account's reserved concurrency in all when no provisioned
  concurrency is set, as AWS's description of the metric says, and that
  both are published while only the scheduled functions run.
- The writer's `max_connections` with a 2 ACU maximum and a 0 minimum
  ([The shared cluster's connections](#the-shared-clusters-connections)).

## The first release and rollback

The hosting service's first deployment is the release that put every app
database operation under one fenced lease
([ADR 0035](../../docs/adr/0035-one-fenced-lease-per-app-database.md))
or a later one, and the service is never rolled back to an artifact from
before it. An earlier artifact makes and drops app databases with no
lease and no fence, and the code keeps no rule for records it wrote. The
service stack, the alarms stack and the DNS exist, and the first
deployment was made from the ADR 0035 release, so no such record exists:
every app record was written by that release or a later one. Of spike items 1 to
7, items 1 and 5 to 7 have a recorded pass; item 4 passed only as far
as its deploys were recorded, item 2 was accepted unpassed
and item 3 was accepted at about 13 minutes against its 15-minute bound
([results](#results-of-5-december-2026)).

The code enforces what it can: every app record carries the store's
format (`format`, 1), and an app record of any other format is refused
wherever it is read and by the database lease's own condition
(`Hosting::UnsupportedFormat`), so nothing is made, changed or dropped
for it. The scheduled jobs leave out every row of such an app
(`app_format_unsupported`), and the recount of web app places refuses
it and closes the count, so the figures function fails and no new web
app is admitted until the record is dealt with and a figures run has
recounted. The data stack creates the records table empty; the first
service deployment is made on that table.

Only format 1 exists, and those checks are best effort for a newer
one: other paths do not check the format (a deploy's settlement or a
grant's removal written just after a record changed format, and the
hourly mend of the edge's entries, which may publish a static site of
such an app again). So rolling back across a future change of the
record format is an operator procedure, not something the code
guarantees. Before such a rollback:

1. Stop the scheduled jobs: set the EventBridge Scheduler schedules
   `leverage-hosting-warm`, `leverage-hosting-figures` and
   `leverage-hosting-database-guard` to `DISABLED`
   (`aws scheduler update-schedule` with `--state DISABLED` and the
   schedule's other settings as `aws scheduler get-schedule` shows
   them).
2. Close the control and admin APIs: set the reserved concurrency of
   `leverage-hosting-control` and `leverage-hosting-admin` to 0
   (`aws lambda put-function-concurrency --function-name <name>
   --reserved-concurrent-executions 0`), so every call is refused.
   Wait 15 minutes, the longest a deploy or teardown worker already
   started may run.
3. Roll back. Deal with every record of the newer format, then enable
   the three schedules again, set the control function's reserved
   concurrency back to `ControlConcurrency`, and remove the admin
   function's (`aws lambda delete-function-concurrency`). A stack
   update does not put back what was changed by hand.

The router goes on serving live apps throughout.

## Roles of the admin API and the teardown worker

The admin API and the teardown worker once ran as the jobs role and the
deploy role, and held what those roles hold for other functions. Each now
has a role of its own, with what its code calls and no more:

| Role | Function | Holds | Does not hold |
| --- | --- | --- | --- |
| `leverage-hosting-admin` | `leverage-hosting-admin` | `GetItem`, `Query`, `PutItem`, `UpdateItem` and `ConditionCheckItem` on the names and records tables and their indexes, `Query` on the figures table, invoke of `leverage-hosting-teardown`, the edge key value store writes (`leverage-hosting-edge-writes`), its own log streams | The Data API, `secretsmanager:GetSecretValue`, invoke of `app-*`, `DeleteItem`, `Scan`, ECR, S3, CloudWatch reads, any `kms:` action |
| `leverage-hosting-teardown` | `leverage-hosting-teardown` | `DeleteFunction`, `GetFunction` and `ListVersionsByFunction` on `app-*`, `ecr:BatchDeleteImage` and `ecr:DeleteRepository` on `apps/*`, the Data API and the database administrator secret (to drop an app's database), `s3:ListBucket` and `s3:DeleteObject` on the sites bucket, DynamoDB on names and records (and `Scan` of records), `Query` and `DeleteItem` on figures, the edge writes, its own log streams | Any `kms:` action, so it cannot sign a receipt and is in no receipt key's policy; `iam:PassRole`; creating, updating or publishing a function; any invoke, itself included |

The deploy role keeps `ecr:GetRepositoryPolicy` and
`ecr:SetRepositoryPolicy`, and no other role holds either. Nothing in
`hosting/`, `infra/` or `scripts/` calls them, but Lambda needs them: during
`CreateFunction` and `UpdateFunctionCode` from an image it uses the caller's
rights, and when the repository's policy lacks the Lambda grant it adds the
grant only if the caller may get and set that policy. The hosting service
makes repositories with no policy, and the app role has no ECR rights, so
without them the first deploy of every new app fails. The deploy role also
keeps the rights its worker's own cleanup needs (`Remover#run`,
`Images.delete_unused`), and still signs receipts through
`DeploySignsReceipts`.

The log rights move in two phases. This change leaves the admin function's
log group on the jobs role and the teardown worker's on the deploy role,
so a service rollback to a release from before this change, which runs
those functions as the old roles again, still logs. A follow-up change
removes both once no such release is a rollback target. The jobs role's
inline policy keeps its name, `run-the-admin-api-and-jobs`: renaming it
may delete the old policy and put the new one, a window with no rights (not
checked against CloudFormation).

The service control policy `HostingRolesPassOnlyTheAppRole` lists both new
roles, so neither can pass any role. The receipt key stacks are unchanged:
their policy already denies `kms:Sign` to every principal but the deploy
role, so the teardown worker, which used to sign through the deploy role,
is now refused by the key as well as by its own policy.

### Updating a deployed account

Update the stacks in this order, each through a change set. The IAM
administrator updates the roles stack, and the operator the rest.

1. The roles stack, with every parameter unchanged. Pass the current
   `ReceiptKeyArns` as it is (`UsePreviousValue=true`): an empty value
   removes `DeploySignsReceipts` and `HostingReadsReceiptKeys`, and the
   deploy worker could no longer sign. The change set should show two new
   roles (`AdminRole`, `TeardownRole`) and changes to `JobsRole`,
   `DeployRole` and `EdgeWrites`, and no replacement of any existing role.
   It goes first: the service stack names the new roles, which must exist
   when it updates the two functions. Until the service stack follows, the
   admin and teardown functions keep running as the jobs and deploy roles,
   which still hold all they held, so nothing is lost in between.
   Before step 3, check that the CloudFormation service role (the
   infrastructure role, `InfraRoleName`) may pass the two new roles,
   `leverage-hosting-admin` and `leverage-hosting-teardown`, to Lambda, as
   it does the others: if its `iam:PassRole` names roles one by one, add
   them, or the update of the two functions fails.
2. The organization stack, in the management account, with every
   parameter at its current value, the four network parameters included
   (`attach-placement-guard.sh` keeps them). It only adds the two role
   names to `HostingRolesPassOnlyTheAppRole`; it may be updated before
   step 3 or after it, but before step 3 covers the new roles from their
   first use.
3. The service stack, through `release_service.py` as in
   [Publishing a service release](#publishing-a-service-release). The
   change set should show the `Admin` and `Teardown` functions modified in
   place (their `Role`), and no replacement. Any release made from this
   template moves them.
4. Afterwards, run `check-guardrails.sh`, call the admin API once through
   the account service (list one account's apps), and take down a
   disposable app. Read the `leverage-hosting-admin` and
   `leverage-hosting-teardown` log groups for `AccessDenied`, and see that
   the `leverage-hosting-admin-failures`, `leverage-hosting-teardown-errors`
   and `leverage-hosting-deploy-errors` alarms stay quiet.

The receipt key stacks, the network, data, database and alarms stacks do
not change. To go back, roll the service stack back to the earlier
release: its functions then run as the jobs and deploy roles again, which
still hold every right they had, the log groups included. Roll the roles
stack back last. Once the follow-up has removed those two log groups
from the jobs and deploy roles, a rollback to a release from before this
change leaves those two functions without logs.

## Rollback and teardown

- Roll back the service by updating it with the previous release's
  `ArtifactBucket`, `ArtifactKey` and `ArtifactObjectVersion`. Roll back
  to a deployed release, never one from before ADR 0035
  ([The first release and rollback](#the-first-release-and-rollback)),
  and never to one that refuses a field a released Mac build sends, such
  as `share_sequence` ([Publishing a service release](#publishing-a-service-release)).
  Use an empty `ArtifactObjectVersion` for an earlier unversioned artifact.
  A failed service stack update rolls back on its own. Either way the
  control function gets a new revision, and that alone closes admission
  of new web apps until the running revision has recounted the count,
  whether or not any request came in between: invoke the figures
  function and check the count as in step 11 of
  [Provisioning order](#provisioning-order), with the `build` it shows
  the control function's revision.
- Stateful resources are retained when their stack is deleted: the
  tables, the bucket, the router's log group, the secrets, the cluster and
  its writer, and the receipt keys and their aliases. The cluster also has
  deletion protection, and the tables deletion protection.
- App functions, `apps/` repositories, app databases and logins, and site
  files belong to no stack: the hosting service makes them. Tear every
  account's apps down through the admin API before removing the service.
- Rotate the receipt key by deploying `leverage-hosting-receipt-key-3`
  with `KeyStatus=next`, adding its ARN to the roles stack, shipping its
  public key in a release (the managed installer packages both public
  keys, as its [rotation steps](../../scripts/runtime-prototype/candidate/README.md#rotate-a-receipt-key)
  say), then updating the service stack to
  `CurrentReceiptKey=2`, `NextReceiptKey=3` and the key stacks' labels.
  Keep a retired key enabled until no released Mac build carries it;
  scheduling its deletion needs the break-glass role.
- To retire the account, detach the placement, permission and region
  guards, then close it from the management account.

[amendment]: ../../docs/adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#amendment-2026-12-02-the-shared-account-is-the-management-account-owners-decision
[amendment-domain]: ../../docs/adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#amendment-2026-12-03-apps-live-under-ageoflevercom-owners-decision
