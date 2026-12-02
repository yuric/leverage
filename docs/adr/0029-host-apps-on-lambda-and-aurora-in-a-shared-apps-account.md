# 0029. Host apps on Lambda and Aurora in a shared apps account

Status: Proposed

## Context

[Hosted apps](../hosted-apps/PRD.md) put an app an agent built on
Leverage's AWS, at an address of its own, private until its owner shares
it. The session of 1 December 2026 decided the runtime (one Lambda function
per app with the Lambda Web Adapter, one database per app on Aurora
Serverless v2 PostgreSQL scaling to 0), one shared member account for every
owner's apps in a new AWS Organization, and four walls between apps
(HA-22). The cost bar is 1,000 idle apps under $50 a month (HA-21). The
proposed answers in that document choose how; this record states the
hosting service those answers add up to. The account service's hosting is
[ADR 0028](0028-host-the-account-service-with-a-web-task-role.md) and does
not change here.

## Decision

**Accounts.** A new AWS Organization whose management account holds no
workloads, since service control policies do not apply to it. The account
service's account joins as a member, and a new member account, the apps
account, holds everything below, in us-east-1. Policies at the root deny
leaving the organization and closing accounts; a policy on the apps
account denies other Regions and creating internet gateways, NAT gateways
and VPC endpoints except by the infrastructure role.

**Apps.** Each web app is a Lambda function (arm64) from its own ECR
repository, which keeps only the live digest. Its functions attach to two
private subnets of a VPC with no way out but TCP 5432 to the cluster, with
one shared security group and a DNS Firewall rule group that resolves only
the cluster's names. They share an execution role that writes their logs
and denies network interface actions to function code. Each has reserved
concurrency 2 and no function URL. A static site is files in one S3 bucket
under the app's prefix.

**Database.** One Aurora PostgreSQL Serverless v2 cluster, minimum 0 ACU,
maximum 4 ACU, with the Data API on. The hosting service makes each app's
database and login through the Data API with the administrator secret; the
login owns only its database, has a connection limit of 5 and a 60-second
idle session timeout. No RDS Proxy.

**Hosting service.** A new code unit, `hosting/`, in Ruby like the account
service, run as Lambda functions outside the VPC: the control API at its own
host, which issues push grants, runs each deploy as steps safe to repeat,
signs receipts with a P-256 key in KMS and serves the admin API; the router;
and scheduled jobs for the hourly figures, the weekly invoke that keeps
functions active and, if the spike needs it, a daily database wake. Its
records, the name table and the figures are in DynamoDB tables in the apps
account, so that no request wakes the cluster to be routed.

**Edge.** One CloudFront distribution with a wildcard certificate, with no
caching for apps, in front of the router's function URL, which refuses any
request without a secret header CloudFront adds. The router finds the app
by host with a 60-second cache, checks the account's state, the gate cookie
or Share, and invokes the app or answers from S3.

**Between services.** The account service calls the hosting admin API with
its task roles over IAM-authenticated function URLs. The hosting service
calls the account service with a signed `sts:GetCallerIdentity` request
that the account service checks with AWS STS. Account deletion reaches the
hosting service through the account service's worker, as a request that is
retried until confirmed. The local API checks receipts against public keys
shipped in the contract.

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
and its egress model is not yet understood; Lambda functions with the
adapter cost nothing idle. A CloudFront Function with a key-value store
cannot exchange the gate's code or wait 5 seconds for a wake. RDS Proxy
costs money idle and keeps the cluster from pausing. VPC interface endpoints
or a NAT gateway would give apps a way out and cost money idle. A database
per app as its own cluster would multiply the cost of waking. The hosting
service's records on the shared cluster would wake it for every page.

## Consequences

Leverage pays for ECR storage of each live image, about $15 a month for
1,000 apps of 150 MB, and for the cluster at 0.5 ACU or more, $43.80 a
month or more, while any app is in use. The Lambda concurrency quota of the
apps account has to be raised to about 2,200 before 1,000 apps. One busy
app slows the others' database. Requests last at most 60 seconds and
answers at most 6 MB. A leaked receipt key stays usable until owners
install a release without it. The account service's worker role gains a
call to the hosting service, which needs an ADR superseding ADR 0028 when it
is built. The new code unit `hosting/` is added to the allowed dependency
directions when it is built. The spike in the Hosted apps document can
still reject the runtime.
