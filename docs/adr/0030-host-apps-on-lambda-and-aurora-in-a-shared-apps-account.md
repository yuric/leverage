# 0030. Host apps on Lambda and Aurora in a shared apps account

Status: Proposed

## Context

[Hosted apps](../hosted-apps/PRD.md) put an app an agent built on
Leverage's AWS, at an address of its own, private until its owner shares
it. The session of 1 December 2026 decided the runtime (one Lambda function
per app with the Lambda Web Adapter, one database per app on Aurora
Serverless v2 PostgreSQL scaling to 0), one shared member account for every
owner's apps in a new AWS Organization, and four walls between apps
(HA-22). The cost bar is 1,000 idle apps under $50 a month (HA-21). The
proposed answers in that document choose how, and some were decided by
Claude for the owner on 2026-12-01, open to override; this record states
the hosting service those answers add up to.

## Decision

**Accounts.** A new AWS Organization whose management account holds no
workloads, since service control policies do not apply to it. The account
service's account joins as a member, and a new member account, the apps
account, holds everything below, in us-east-1. Policies at the root deny
leaving the organization and closing accounts. Policies on the apps account
deny other Regions; creating internet gateways, NAT gateways and VPC
endpoints except by the infrastructure role; making or changing an `app-`
function outside the apps' VPC, subnets and security group; function URLs
except on the hosting service's own functions; granting anyone the right to
invoke an `app-` function; and disabling or deleting the receipt keys
except by the break-glass role. The hosting service's role may pass only
the app execution role.

**Domain.** Apps live at `<name>.<apps domain>`, a domain bought for apps
alone, not under `ageoflever.com`, submitted to the Public Suffix List.
Leverage chooses each name: the catalog entry's short name and four random
characters, never reused.

**Apps.** Each web app is a Lambda function (arm64) named `app-<id>`, from
an ECR repository of its own, which keeps the live digest and, while a new
version runs beside it, the previous one. Its functions attach to two
private subnets of a VPC with no way out but TCP 5432 to the cluster, with
one shared security group and a DNS Firewall rule group that resolves only
the cluster's names. They share an execution role with no logs permission
and an explicit deny on every action from function code, keeping only the
network interface actions Lambda needs; apps write no logs. Each has
reserved concurrency 2, a 60-second timeout and no function URL. The
generated stacks connect lazily, never migrate at start, and answer the
adapter's events path without touching the database. A static site is
files in one S3 bucket under the app's prefix.

**Database.** One Aurora PostgreSQL Serverless v2 cluster, minimum 0 ACU,
maximum 4 ACU, with the Data API on, no IAM roles, and
`rds.allowed_extensions` limited to `plpgsql`, `pgcrypto`, `citext` and
`uuid-ossp`. The hosting service makes each app's database and login
through the Data API with the administrator secret, sending a SCRAM
verifier rather than a password, and re-runs the grant script before every
function change. The login owns only its database, with a connection limit
of 5, a 60-second idle session timeout, a 256 MB temporary file limit, a
25-second statement timeout backed by a job that ends statements over 60
seconds, and a 1 GB size limit. No RDS Proxy.

**Hosting service.** A new code unit, `hosting/`, in Ruby like the account
service, run as Lambda functions outside the VPC: the control API at its own
host, which issues push grants, runs each deploy as steps safe to repeat,
signs receipts with a P-256 key in KMS and serves the admin API; the router;
and scheduled jobs for the hourly figures, the weekly invoke of every app in
one window that keeps functions active, the minute job that runs only while
the cluster is awake and, if the spike needs it, a daily database wake. Its
records, the name table and the figures are in DynamoDB tables in the apps
account, so that no request wakes the cluster to be routed.

**Edge.** One CloudFront distribution with a wildcard certificate, with no
caching for apps and a 45-second origin response timeout, in front of the
router's function URL, which refuses any request without a secret header
CloudFront adds. The router finds the app by host with a 60-second cache,
checks the account's state, the gate cookie or Share, answers the reserved
gate path itself, strips the gate cookie in both directions, and invokes
the app or answers from S3, always within 30 seconds.

**Between services.** The account service's web task role calls the
hosting admin API for the admin page, and its worker role delivers account
states and teardowns, both over IAM-authenticated function URLs. The
hosting service calls the account service with a signed
`sts:GetCallerIdentity` request carrying a signed audience header, which
the account service checks only at `sts.us-east-1.amazonaws.com`. The local
API checks receipts, bound to the action, task and workspace, against public
keys shipped in the contract.

**Pushing.** For a push grant the hosting service takes a 15-minute role
session limited to pushing to the one app's repository, and gives the
helper an ECR global token from it with a 15-minute lifetime; a global
token can be as short as 5 minutes, where a regional one lasts 12 hours
([ECR authentication](https://docs.aws.amazon.com/AmazonECR/latest/userguide/registry_auth.html)).
The hosting service deploys only the approved digest, so any other image
pushed with the token changes nothing that runs.

## Alternatives considered

A Fargate service per app was costed in the session at about $270 a month
for 1,000 idle apps and rejected. Lambda Web Functions, launched in October
2026, run an HTTP server without the adapter, but each environment is
billed for its memory for as long as it runs, between requests included,
and they need their own origin access setup in CloudFront. The per-app
Lambda function stays, decided by Claude for the owner on 2026-12-01, open
to override; the spike's optional measurement 13 compares a Web Function's
idle billing and its handling of a POST through CloudFront, so the choice
can be revisited on evidence. A CloudFront Function with a key-value store
cannot exchange the gate's code or wait 5 seconds for a wake. RDS Proxy
costs money idle and keeps the cluster from pausing. VPC interface endpoints
or a NAT gateway would give apps a way out and cost money idle. A database
per app as its own cluster would multiply the cost of waking. The hosting
service's records on the shared cluster would wake it for every page. One
shared ECR repository for all apps would make a push grant reach every
app's images. `ageoflever.com` for apps would put their cookies, reputation
and requests on the account service's site.

## Consequences

Leverage pays for ECR storage of each live image, about $15 a month for
1,000 apps of 150 MB, and for the cluster at 0.5 ACU or more while any app
is in use. A month with 10 of 1,000 apps used 12 hours a day costs about
$55 to $65, above the $50 idle bar; the owner confirms that bar. The Lambda
concurrency quota of the apps account has to be raised to about 2,200
before 1,000 apps. One busy app slows the others' database. Requests last
at most 60 seconds and answers at most 6 MB. Apps have no logs to debug
with. Misuse of the receipt key's Sign permission stays checkable until
owners install a release without the key. The web task role and the worker
role of [ADR 0028](0028-host-the-account-service-with-a-web-task-role.md)
each gain calls to the hosting admin API, which changes their scopes and
needs an ADR superseding ADR 0028 when it is built. The new code unit
`hosting/` is added to the allowed dependency directions when it is built.
The spike in the Hosted apps document can still reject the runtime.
