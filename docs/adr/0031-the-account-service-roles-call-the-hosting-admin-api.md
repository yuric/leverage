# 0031. The account service's task roles call the hosting admin API

Status: Accepted

Proposed on 2026-12-02 and accepted the same day by Claude as the owner's
delegated judge, open to the owner's override. The owner has not read it
yet.

## Context

[ADR 0028](0028-host-the-account-service-with-a-web-task-role.md) gives
the account service's worker task role SES sending and nothing else, and
its web task role the profile-image bucket and nothing else.
[Hosted apps](../hosted-apps/PRD.md) needs both roles to call the hosting
service's admin API, and the account service to answer calls from the
hosting service ([ADR 0030](0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#between-services),
FR-182 to FR-185). ADR 0030's consequences ask for an ADR superseding ADR
0028's role scopes when this is built. An accepted ADR is not rewritten,
so this one states the whole current hosting decision of the account
service and supersedes ADR 0028.

## Decision

Run the existing Rails image on ECS Fargate in us-east-1. One service runs
Puma behind a host-specific HTTPS listener and one runs the outbox worker.
Each release uses an immutable ECR image digest. RDS PostgreSQL runs in two
dedicated private subnets with an isolated route table. A database security
group allows connections from account tasks; Rails connects with an
application database role over verified TLS. A separate release task
prepares this role.

The task roles, each scoped to what its process does:

- The **worker** role sends mail with SES from the one configured address,
  and may invoke the hosting admin API's function URL
  (`lambda:InvokeFunctionUrl` with `AWS_IAM` authentication, and
  `lambda:InvokeFunction` only through a function URL) on that one
  function in the apps account. It delivers Lock and Unlock as account
  states and account deletions as teardown requests, from rows written in
  the transaction of the change, as it delivers mail requests, retrying
  until the hosting service confirms (FR-184, FR-185).
- The **web** role reads, writes and deletes only the objects of the
  private profile-image bucket of
  [ADR 0026](0026-store-profile-images-on-s3-with-active-storage.md), and
  may invoke the same function URL, for the admin page's apps, Make
  private, Take down and the gate's lookup of an app's owner (FR-092,
  FR-093, FR-182, FR-183).

Both permissions exist only when the IAM bootstrap stack is given the apps
account. The hosting service's function URL policy allows these two roles
by name and answers each call only to the role
[hosting-api.md](../hosted-apps/hosting-api.md#account-service-calls)
names for it; the account service signs each call with SigV4 for the
service `lambda` with its task's credentials.

The other direction needs no AWS permission in the account service. The
web process answers `/hosting/v1/` only to a caller whose signed
`sts:GetCallerIdentity` request, which it forwards to
`sts.us-east-1.amazonaws.com` and to no other host, names the route's role
of the configured apps account. A forwarded request carries no credential
of the account service, and STS answers it for the signer. The account
service keeps each accepted signature for its five-minute freshness
window, so a captured header is good for one call.

## Consequences

The consequences of ADR 0021 and ADR 0028 still hold: a single database
instance and one task per service, possible sign-in interruption during
maintenance, 14 days of encrypted automated backups, and the costs
Leverage pays. In addition:

- The IAM administrator updates the IAM bootstrap stack with the apps
  account before the service stack is given the admin function URL, in
  the order [Account operations](../../infra/accounts/README.md#hosted-apps)
  gives.
- A compromised web or worker task can call the admin API as its role:
  the web role can make any app private or take it down, the worker role
  can lock, unlock or tear down any account's apps. The hosting service
  refuses each role the other's calls.
- Lock, Unlock and teardown requests wait in the database while the admin
  function URL is unset or the hosting service does not confirm, and the
  worker retries them with backoff up to every 15 minutes. Their age is a
  new thing to monitor beside the mail backlog.
- The worker and the web process make outbound HTTPS calls to the apps
  account's function URL and to STS; the tasks' security group already
  allows outbound HTTPS.
