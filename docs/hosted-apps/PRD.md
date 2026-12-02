# Hosted apps

Status: Proposed on 1 December 2026 in an office hours session with the
maintainer, for eng review. On 1 December 2026 the owner decided to include
Hosted apps in this build. The [proposed answers](#proposed-answers) to its
open questions, the requirement changes they make and
[ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
are a proposal awaiting the owner's acceptance. Answers marked "Decided by
Claude for the owner, 2026-12-01, open to override" were ruled on by the
owner's delegated judge after an adversarial review; the owner can still
change them. Nothing here is accepted into the [main PRD](../PRD.md) yet.
The `HA-` IDs refer to this proposal. It needs the
[admin page](../admin/PRD.md) first.

Hosted apps put an app an agent built on Leverage's AWS, with a database and
an address, so its owner can use it and share it. The owner is asked first.
Today what an agent builds stays on the owner's Mac and the task ends with
a work reference, a folder path.

## Design reference

The last section of the [admin wireframe](../admin/wireframe.html), "Not
admin", sketches the Live app card on the Mac task page. Its states are
listed under HA-16.

## Why

A person who has never opened a terminal can take an Imaginarium prompt to
Done, but can only use the result on their own Mac. A link makes it real: a
to-do app opened on a phone, a birthday site sent to someone. It also gives
the owner something to show other people, which brings new owners in.

## Decisions taken in the session

Two decisions were changed after the session, as marked.

- **Scope.** Tasks from Imaginarium prompts that declare a deployable stack
  come first. Any task follows in a later version.
- **Access.** An app is private behind its owner's Leverage sign-in until
  the owner turns on Share, which makes a public link.
- **Limit and cost.** Every verified account, free or paid, may have a
  number of live apps set on the admin page, 1 by default. Apps sleep when
  nobody uses them.
- **Where it runs.** A new AWS Organization for Leverage. The account
  service's AWS account joins it, and every owner's apps run in one shared,
  new member account, not one per owner. Apps live at `<name>.<apps
  domain>`, on a domain bought for apps alone, not under `ageoflever.com`
  (changed by answer 4; decided by Claude for the owner, 2026-12-01, open
  to override).
- **Runtime.** The app's container image runs on AWS Lambda with the Lambda
  Web Adapter, one function per app. The database is Aurora Serverless v2
  PostgreSQL scaling to 0 capacity, one database per app. A Fargate service
  per app was costed at about $270 a month for 1,000 idle apps against about
  $25 for Lambda, mostly load balancers and their addresses, and was
  rejected. Apps are therefore stateless HTTP apps: no websockets, no work
  between requests, no request over 60 seconds (changed from 15 minutes by
  answer 8; decided by Claude for the owner, 2026-12-01, open to override).
- **Who builds.** The owner's Mac builds the ARM64 image with Docker, which
  Leverage already needs. Agents never hold AWS credentials, and Leverage's
  cloud never builds an owner's source.
- **Who approves.** A deploy always asks the owner. The orchestrator never
  approves it.
- **Tenant isolation.** The maintainer commits to four minimum walls between
  apps in the shared account (HA-22); eng review chooses how.

## Out of scope for version 1

- Deploying a task that is not from a deployable Imaginarium prompt.
- Stacks other than the two below, websockets and background work.
- Custom domains, and apps that call services outside AWS.
- Copies of a shared app for other people ("Try your own copy").
- A different number of apps per plan.
- Logs of an app's own output: apps write no logs in version 1 (answer 1).

## Requirements

HA-2 to HA-6, HA-9, HA-11 to HA-15, HA-17 to HA-21 changed, and HA-23 to
HA-27 were added, with the [proposed answers](#proposed-answers). Each
change names its question.

| ID | Requirement |
| --- | --- |
| HA-1 | FR-029 changes: every catalog entry still runs on the owner's Mac with no account or cloud service; a deployable entry also names its stack, static site or web app with PostgreSQL, and the optional outward action Deploy a live app, which the owner can waive. IM-23 changes the same way. |
| HA-2 | A deployable entry's prompt tells the agent to write the stack's manifest: the stack, the port, the health check path and, for the web app, that it needs a database. Leverage generates the Dockerfile for each stack from the manifest. A missing or invalid manifest fails the build with a plain reason. The generated web app stack connects to its database only when a request first needs it, never runs migrations when it starts, runs them when the hosting service sends it a migrate event, and answers the Web Adapter's events path without touching the database. (Question 10 adds the last sentence.) |
| HA-3 | The deploy builds only from a local folder. The helper resolves the task's work reference; for an Imaginarium task it is the app's per-task work folder. A reference that is not an existing local folder refuses the deploy with a plain reason. The server still never opens it. (Question 11: the helper, not the Mac app, resolves it.) |
| HA-4 | When a builder submits a task whose entry is deployable, through any client, the server asks the helper, through a new helper request kind, to snapshot the work folder. The helper makes a read-only copy in the support folder and calls a new command, Record work snapshot (caller: the helper), with the copy's SHA-256 content hash, which the server records on the submission. Review is not offered until the snapshot is recorded, and the review's work reference is the snapshot. If the snapshot cannot be taken, the task holds with a new reason, `snapshot_failed`, and a Needs you item gives the reason and offers Try again and Waive; Waive waives Deploy a live app and the review goes on with the work folder. (Question 11.) |
| HA-5 | When the review passes, the task enters Finishing and Deploy a live app waits in a new action state, `awaiting_build`, instead of being requested at once. The helper builds the image from the snapshot through a new helper request kind, refuses if the snapshot's hash differs from the one recorded at Submit, and calls a new command, Record image digest (caller: the helper, acting as the app), which stores the digest and then runs `action.requested`. |
| HA-6 | If the build cannot start (the Mac app is closed, or Docker is not running), the task holds with a new reason, `build_unavailable`, and a Needs you item says what to start and offers Waive, which waives Deploy a live app. The build retries when the app next runs. (Question 11 adds Waive.) |
| HA-7 | Deploy a live app always goes to the owner (`owner_approval`). The approval shows and binds the image digest; the hosting service runs only that digest. |
| HA-8 | The helper, acting as the app, carries the action out, not the builder seat. It announces Start action (the helper becomes an allowed caller for this action) when the hosting service issues a push grant for that one image, valid for minutes, then pushes. The hosting service creates the function, database and route and runs the health check. |
| HA-9 | The hosting service returns a signed receipt naming the app's address, the digest it answers with, and the action, task and workspace it was deployed for. A new command, Record deploy receipt (caller: the helper), checks the signature against the hosting service's public keys shipped in the contract, and checks the digest, action, task and workspace against its own, and reports the action done. A builder's report alone does not finish it. (Question 9.) |
| HA-10 | The builder's fresh Finishing lease excludes Deploy a live app, and a task whose only open action is a deploy grants no builder lease. |
| HA-11 | A build failure, before Start action, lets the helper stop the action (`action_stopped`, the helper becomes an allowed caller of Stop action for it) with the usual choices, including Return for rework. A failure after Start action holds the task with a new reason, `deploy_failed`, and a Needs you item offers Try again and Waive. Try again is a new command, Retry deploy (caller: the owner), which closes the hold and deploys the same digest under the same approval. Waive tears down only what that deploy created: an earlier version of the same app that is live stays, with its database. (Question 14 adds the last sentence's limit.) |
| HA-12 | Each app gets a database and a database login of its own on the shared cluster, created at its first deploy and kept across later deploys of the same app. The login owns only its database, is the only role allowed to connect to it, has a connection limit, and has its idle sessions closed after 60 seconds. A database over 1 GB stops accepting the login's connections, and the Live app card says the database is full. Taking the app down deletes both. (Questions 1, 2 and 10.) |
| HA-13 | One CloudFront distribution with a wildcard certificate serves `*.<apps domain>`. A router function in the apps account, outside the apps' network, picks the app by host from a name table, checks access, and invokes the app's function or, for a static site, answers with its files from S3 (no function and no database). A static file over 4 MB is answered with a redirect to an S3 address signed for one minute. The router answers every request within 30 seconds; CloudFront's origin response timeout is 45 seconds and an app's function timeout is 60 seconds. (Questions 4 and 8.) |
| HA-14 | A visitor without a valid gate cookie is sent to `accounts.ageoflever.com`, which, when the signed-in account owns the app or is an admin ([AD-7](../admin/PRD.md#requirements)), sends them back with a one-time code valid for seconds to the reserved path `/.leverage/gate` of the app's host. The router answers that path itself, never the app, exchanges the code with the account service, server to server, and sets a `__Host-` cookie for that one app host. The router removes the gate cookie from every request before the app sees it, and drops any `Set-Cookie` for the gate cookie's name from the app's answers. An admin's open is recorded. With Share on, the router lets anyone in. The apps domain is submitted to the Public Suffix List. (Questions 4 and 12.) |
| HA-15 | App responses are not cached at the edge, and the router reads the name table, which also carries the owning account's state (HA-23), with at most a 60-second cache, so turning Share off or locking the account takes effect within one minute. (Question 12 adds the account's state.) |
| HA-16 | The task page shows a Live app card in these states: building, waiting for approval (with the digest, Approve deploy, Waive and the apps it uses), putting it online, live and private (Open, Copy, a QR code, Share off, Remove app, apps used), shared (Copy link, Share on), no app left, failed before start (Return for rework, Waive), and failed after start (Try again, Waive). |
| HA-17 | An app that nobody uses costs no compute. If an app has not answered a GET or HEAD request within 5 seconds, a page visit gets a "Waking up" page that retries on its own, and any other GET or HEAD gets 503 with Retry-After, never HTML. A request with any other method waits up to 30 seconds and then gets 503 with Retry-After, so that a slow write is not reported failed while it may still finish. (Question 10 adds the other methods.) |
| HA-18 | The hosting service enforces the live apps limit from the admin page ([AD-16](../admin/PRD.md#requirements)) by app, not by deploy: an app holds a place from its first push grant until it is taken down or its failed first deploy is waived, and a later deploy from the same task updates that app without another place. The hosting service refuses a push grant for a new app over the limit. A lowered limit leaves running apps alone and refuses new apps until the account is under it. (Question 14.) |
| HA-19 | The hosting service owns app records and figures. It offers the account service an admin API to list an account's apps, read an app's figures, make an app private, take it down, set an account's state (HA-23) and tear an account down (HA-24), and it reads the live apps limit from the account service. Accounts are identified by the hosted account ID. Both directions authenticate with the calling service's AWS role, with no shared secret: the account service's web task role reads and makes the admin's changes, and its worker role delivers account states and teardowns. (Questions 12, 13 and 15.) |
| HA-20 | The router writes one line per request, with no IP address in it, and the hosting service folds the lines each hour into each app's figures for the admin page as [AD-7](../admin/PRD.md#requirements) lists them. Visitors are counted with a key that changes weekly. A database's size is read only while the cluster is already awake. The lines are kept 14 days; the daily figures are kept until the app is taken down. (Question 7.) |
| HA-21 | 1,000 idle apps cost under $50 a month. A month in which 10 of 1,000 apps are used during the day costs what [answer 10](#proposed-answers) prices, and the owner confirms that bar. That rules out a NAT gateway, VPC interface endpoints, RDS Proxy and a Secrets Manager secret per app; per-app database credentials go in the function's encrypted environment. (Questions 1 and 10.) |
| HA-22 | Apps are walled off from each other: an app cannot reach another app's function or network; it has no outbound internet; its code runs with no AWS permissions; and its database login reaches only its own database, with no grants on any other. |
| HA-23 | The hosting service keeps a state for each account: active, disabled or being torn down. The account service sets it to disabled when the account is locked ([AD-12](../admin/PRD.md#requirements)) and back to active on Unlock. The router refuses every request to a disabled account's apps, whatever cookie it carries, and the hosting service refuses push grants and deploys for it. (Question 12.) |
| HA-24 | Deleting a hosted account writes a teardown request in the account service's database in the same transaction, and the account service's worker sends it to the hosting service until the hosting service confirms it. The hosting service first marks the account as being torn down, which refuses new grants and stops any deploy in progress at its next step, then removes each app's route, function, database, image and files. (Question 13.) |
| HA-25 | Only the hosting service can make or change an app's function, and only inside the apps' network: an organization policy refuses making or changing an app function outside the apps' VPC, subnets and security group, refuses a function URL on any function but the hosting service's own, refuses granting another principal the right to invoke an app, and lets the hosting service pass only the app execution role. (Question 1.) |
| HA-26 | Every app has an address on the apps domain whose name Leverage chooses: the catalog entry's short name and four random lowercase letters and digits. A name is never given to another app, even after its app is taken down. (Question 6; decided by Claude for the owner, 2026-12-01, open to override.) |
| HA-27 | An abuse address is published on the marketing site, in the terms, and on the "Waking up" and gate pages. An admin who reads a report uses Make private or Take down ([AD-7](../admin/PRD.md#requirements)). (Question 5; decided by Claude for the owner, 2026-12-01, open to override.) |

## Live app card states

Decided in the design review on 1 December 2026, for HA-16.

| State | What the owner sees |
| --- | --- |
| Building and deploying | A checklist of four steps: Build on this Mac, Upload to Leverage, Start the database, Check it answers. The current step is named, such as "Uploading to Leverage…", and from 30 seconds on the elapsed time shows, such as "1 min 20 s". |
| Build not possible | "Open Docker to build this app." with Try again |
| Failed at a step | The step and the reason in plain words, such as "Couldn't put it online: the app didn't answer its health check within 2 minutes.", with the choices HA-11 allows |

## Done when

1. "Pocket to-do", sent from the Imaginarium, reaches Done with a private
   address that its owner opens on a phone (HA-1 to HA-9).
2. While private, another signed-in account and a signed-out visitor
   cannot open it; with Share on, a signed-out visitor can, and within a
   minute of turning Share off, cannot (HA-14, HA-15).
3. A saved to-do is still there after the app and its database have slept
   and woken; the first visit shows "Waking up" and the wake takes under 30
   seconds, including once after the database has slept more than 24 hours
   (HA-12, HA-17).
4. A second app at the limit of 1 is refused by the hosting service, and a
   second deploy of the same app is not (HA-18).
5. A folder changed after Submit and an image other than the approved
   digest are both refused, and the task is not Done without the receipt
   (HA-4 to HA-9).
6. A static-site entry deploys to S3 and opens at its address (HA-13).
7. The priced model in [answer 10](#proposed-answers), with its inputs
   replaced by the measured sample that answer describes, shows 1,000 idle
   apps under $50 a month, and gives the cost of the month with 10 apps in
   use for the owner to confirm (HA-21).
8. With two apps of two accounts deployed, each app's code fails to reach
   the other app, the internet, any AWS API, and the other app's database,
   and the credentials an app can read do nothing useful outside it
   (HA-22).
9. Within a minute of locking an account, its owner's existing gate cookie
   no longer opens its app; an account deleted while the hosting service
   cannot be reached has no app, database or image left once it can
   (HA-23, HA-24).
10. Each guard of HA-25 refuses an attempt to break it.

## Build order

1. The spike in [The spike](#the-spike). The bar is a wake under 30
   seconds in 5 of 5 cold wakes and in the wake after more than 24 hours,
   and every wall and guard holding; otherwise the runtime is reconsidered.
2. [ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
   for the hosting service, then the AWS Organization, its management
   account, the apps member account and its organization policies as
   CloudFormation under `infra/hosted-apps/`, with the Lambda concurrency
   quota raised for the apps' reserved concurrency (question 2), and the
   apps domain bought and its hosted zone made.
3. The manifest formats, the Dockerfiles and two deployable Imaginarium
   entries.
4. The hosting service: push grants, functions, databases, the router,
   the gate, Share, receipts, account states, teardown and the admin API.
5. The server's new action state, hold reasons and commands, as listed in
   [Changes to the main PRD at acceptance](#changes-to-the-main-prd-at-acceptance).
6. The Mac side: the snapshot at Submit, build and push, the Live app card.
7. The account service: the calls of HA-19, the teardown request of HA-24,
   the hosted session checks the hosting service asks for, and the ADR
   that supersedes ADR 0028's role scopes (answer 13).

## The spike

The spike answers what reading cannot: wake times, and whether the walls,
the guards and the database setup work as answered below. The maintainer
runs it, in a sandbox account in us-east-1 that belongs to a sandbox
organization, so that its organization policies can be tried; never the
account service's account. Nothing in it is kept.

Resources:

- A VPC with two private subnets in two Availability Zones, no internet
  gateway, no NAT gateway and no VPC endpoints. Security group `apps` allows
  outbound TCP 5432 to security group `db` only; `db` allows inbound TCP
  5432 from `apps` only. A Route 53 Resolver DNS Firewall rule group allows
  only the cluster's endpoint names and blocks every other name.
- An Aurora PostgreSQL cluster, version 17.4 or later (auto-pause needs
  16.3 or later, the Data API 17.4 or later in this version line), with one
  `db.serverless` writer, minimum 0 ACU, maximum 4 ACU, 300 seconds until
  auto-pause, the Data API on, no IAM roles, `rds.allowed_extensions` set
  as in answer 1, and its administrator password in Secrets Manager.
- Two databases and logins made through the Data API as in
  [answer 1](#proposed-answers), `app_a` and `app_b`.
- Two ECR repositories, one per app as in ADR 0030, and the image of a small
  to-do web app with PostgreSQL, built on a Mac for `linux/arm64` with the
  Lambda Web Adapter, made as HA-2 says, pushed with a 15-minute role session
  scoped to its repository and a 15-minute ECR token.
- Two Lambda functions from that image, `app-a` and `app-b`, arm64, 512 MB,
  60-second timeout, reserved concurrency 2, in the two subnets with
  security group `apps`, sharing the app execution role of answer 1, each
  with its own database's login.
- A router function, not in the VPC, with a function URL that checks a
  secret header, behind a CloudFront distribution on its default
  `cloudfront.net` name with a 45-second origin response timeout.
- The organization policy of HA-25 attached to the sandbox account, and a
  role standing in for the hosting service.

Measurements:

1. Five cold wakes: with the cluster paused (`ServerlessDatabaseCapacity`
   at 0) and no warm function, time a page visit from the request to the
   first byte of the app's answer, and note when "Waking up" showed.
2. One wake after the cluster has been paused more than 24 hours, the
   "deeper sleep" AWS describes ([Aurora auto-pause][aurora-pause]).
3. That the cluster pauses within 10 minutes of the last request while
   the functions' environments are still warm, which tests the 60-second
   idle session timeout of answer 2.
4. That `CREATE ROLE` with a SCRAM verifier, `CREATE DATABASE`, `REVOKE`,
   `ALTER ROLE ... SET` (including `temp_file_limit`) and
   `pg_database_size` all run through the Data API without a transaction,
   and whether the login can override each setting in its own session.
5. From `app-a`'s code: an HTTPS request to a public address, a DNS lookup
   of a public name, a call to any AWS API (`sts:GetCallerIdentity`), a
   TCP connection to `app-b`'s function, a connection to `app-b`'s database
   with `app-a`'s login, and `CREATE EXTENSION dblink`. All six must fail.
6. Credential leaks: `app-a` returns its AWS credentials in an answer. From
   outside AWS's network, with them: `sts:GetCallerIdentity` (expected to
   answer, since no policy can deny it), `logs:PutLogEvents`,
   `ec2:CreateNetworkInterface` and `lambda:InvokeFunction` on `app-b`. All
   but the first must fail.
7. Each guard of HA-25, as the stand-in hosting role: create and update an
   `app-` function without the VPC, with another subnet and with another
   security group; add a function URL to `app-a`; add a permission letting
   another principal invoke `app-a`; pass a role other than the app
   execution role. All must fail.
8. Deploy timing: from the push to the app answering its health check,
   including the time a new function in the shared network interface
   stays Pending.
9. A side-by-side update: publish a second version of `app-a`, switch the
   router to it, and check the previous version still runs while its image
   is kept; delete the previous image and see the old version go Inactive
   ([function states][lambda-states]).
10. The images' compressed size in ECR, which drives the idle cost
    (answer 10).
11. That an invocation the router stops waiting for at 5 seconds still runs
    to its end, so the next visit finds the app awake.
12. The weekly warm invoke of answer 10: invoke both functions with an
    event and check the cluster stays paused.
13. Optional: one Lambda Web Function from the same image, to measure what
    it bills while idle and whether CloudFront's origin access control
    passes a browser's POST to it without a body hash ([Web Function
    origins][cf-oac-lambda-web]). This lets the per-app Lambda choice be
    revisited on evidence (decided by Claude for the owner, 2026-12-01,
    open to override).

Cost of a day, from the price pages: Aurora at about 2 ACU awake for 4
hours of tests is about $0.96 at $0.12 per ACU-hour ([Aurora
pricing][aurora-price]), and the resume in AWS's own example starts at 2
ACU; storage, Lambda, ECR, CloudFront, DNS Firewall, the Data API and logs
come to cents; the secret is $0.40 a month, prorated. A day costs under
$3, and leaving the paused cluster a second day for measurement 2 adds
cents. The optional Web Function bills memory while its environment runs
(unverified for how long it stays up idle; [Lambda pricing][lambda-price]),
cents for a day. A cluster left at a 0.5 ACU minimum by mistake costs $1.44
a day. Delete the stacks, the repositories and the secret afterwards.

## Proposed answers

Each question keeps its text. The answer gives the choice, why, the cost or
risk, and what would make it wrong. Prices are us-east-1 list prices read
on 1 December 2026. A fact marked unverified was not confirmed on an AWS
page and is a spike measurement or a check at build.

1. **How the walls of HA-22 are built**: network placement of the app
   functions without a NAT gateway, and how each app's database login is
   created and limited.

   **Answer.** Network: all app functions attach to two private subnets of
   one VPC that has no internet gateway, NAT gateway or VPC endpoint, with
   one shared security group whose only outbound rule is TCP 5432 to the
   cluster's security group. A function attached to a VPC reaches only what
   the VPC reaches ([Lambda VPC][lambda-vpc]), so this gives no outbound
   internet and no route to any AWS API. One shared group also means one
   network interface per subnet for all apps, since Lambda shares them by
   subnet and group ([Lambda VPC][lambda-vpc]). A Route 53 Resolver DNS
   Firewall rule group allows only the cluster's endpoint names, which
   closes DNS lookups as a way out. Apps have no function URL; only the
   router's role may invoke them.

   Permissions: the apps share one execution role. It has no logs
   permission, so apps write no logs in version 1, and it has an explicit
   deny on every action when `lambda:SourceFunctionArn` is present, which
   Lambda adds to calls from function code and to its log writes
   ([source function ARN][lambda-source-arn]). It keeps only the network
   interface actions, which Lambda uses without that key. Credentials read
   from the function's environment are therefore useless; spike
   measurement 6 checks it from outside AWS. The guards of HA-25 are an
   organization policy on the apps account, so that even the hosting
   service's own role cannot place an app outside the network: Lambda's
   `lambda:VpcIds`, `lambda:SubnetIds` and `lambda:SecurityGroupIds`
   condition keys refuse `CreateFunction` and `UpdateFunctionConfiguration`
   on `app-` functions outside them ([Lambda VPC][lambda-vpc]); function
   URL actions are refused except on the hosting service's own functions,
   the router, the control API and the admin API, which need them;
   `AddPermission` is refused on `app-` functions; and `iam:PassRole` for
   the hosting role names only the app execution role, passed to Lambda.
   Spike measurement 7 tries each guard.

   Database: each login is made by the hosting service through the RDS
   Data API with the cluster's administrator secret. The hosting service
   computes a SCRAM-SHA-256 verifier and sends only that, so no plain
   password is in any statement; the plain password goes only into the
   function's encrypted environment. Every deploy, before the function is
   made or changed, re-runs the whole grant script, each statement safe to
   repeat: `CREATE ROLE app_<id> LOGIN PASSWORD 'SCRAM-SHA-256$...'
   CONNECTION LIMIT 5` if absent, `CREATE DATABASE app_<id> OWNER
   app_<id>` if absent, `REVOKE ALL ON DATABASE app_<id> FROM PUBLIC`,
   `REVOKE CONNECT` on `postgres` and `template1` from `PUBLIC`, and the
   settings of answers 2 and 10. The login is not a member of
   `rds_superuser` and has no `CREATEDB` or `CREATEROLE`. The cluster has
   no IAM roles, so the extensions that reach S3 or Lambda have nothing to
   act with, and its parameter `rds.allowed_extensions` lists only
   `plpgsql`, `pgcrypto`, `citext` and `uuid-ossp`, which keeps out
   `dblink` and `postgres_fdw`, the extensions that open connections from
   the database.

   Cost and risk: DNS Firewall is about $0.60 per million queries (from a
   re:Post answer, unverified on the price page); idle apps make none.
   Every login can still read the names of other databases and roles in
   the shared catalogs, and `pg_stat_activity` shows every session's role,
   database and state, though not another role's query text, so names carry
   an opaque ID and nothing about the owner. Whether the Data API runs
   `CREATE DATABASE` outside a transaction is unverified (spike measurement
   4). An app that needs its logs to find a bug has none. Wrong if: an app
   ever needs to call a service outside AWS or an AWS API, which version 1
   excludes.

2. **Database connections from Lambda** within the cost bar: a connection
   limit on each app's database login, or another Postgres-protocol option.
   The RDS Data API would change the stack and break parity with the Mac.

   **Answer.** Plain Postgres connections, bounded at three levels. Each app
   function has a reserved concurrency of 2, which caps it at two
   environments and costs nothing ([reserved concurrency][lambda-reserved]);
   the generated stack opens one connection per environment, and only when
   a request first needs it (HA-2); and the login has `CONNECTION LIMIT 5`,
   which leaves room for environments being replaced. The login also has
   `idle_session_timeout` set to 60 seconds, so the server closes a
   connection held by a frozen, warm environment: while any user connection
   is open, Aurora does not pause ([Aurora auto-pause][aurora-pause]). The
   generated stack reconnects on its next request. RDS Proxy is ruled out
   twice: it costs money while idle and it keeps the cluster from pausing
   ([Aurora auto-pause][aurora-pause]). The Data API stays for the hosting
   service's own statements only.

   Cost and risk: reserved concurrency counts against the account's
   concurrency quota, 1,000 by default and lower for new accounts, and 100
   must stay unreserved ([Lambda quotas][lambda-quotas],
   [reserved concurrency][lambda-reserved]). 1,000 apps need a quota of
   about 2,200, raised before launch. With a maximum of 4 ACU the cluster
   allows about 840 connections, and with a minimum of 0 never more than
   2,000 ([Aurora capacity][aurora-capacity]); at 5 per login, 168 apps
   can be busy at once before the cluster refuses connections. An app
   whose two environments are busy answers its third visitor with a
   throttle. Wrong if: shared apps draw real traffic, when the reservation
   per app becomes a setting.

3. **The shared cluster wakes for everyone.** Any active app keeps it awake,
   about $44 a month while it is. Accept, or split it.

   **Answer.** Accept one cluster. While any app is in use the cluster costs
   at least 0.5 ACU × $0.12 × 730 hours = $43.80 a month ([Aurora
   pricing][aurora-price]), which confirms the figure; answer 10 prices the
   month in which apps are actually used. Splitting does not lower that
   cost: each extra cluster that wakes adds its own. A maximum of 4 ACU
   bounds the worst month at about $350, and a CloudWatch alarm on
   `ServerlessDatabaseCapacity` tells the maintainer when the cluster stays
   above its minimum. A busy app slows the others; the limits of answers 2
   and 10 keep one app from taking all connections, disk or time. Wrong if:
   one app keeps the cluster busy for days, when it moves to a cluster of
   its own, or more than a few thousand databases make one cluster slow to
   resume (unverified, not measured).

4. **Cookies before the Public Suffix List entry ships.** Until browsers
   carry it, an app can set cookies for `.apps.ageoflever.com` and
   `.ageoflever.com`, which can affect other apps' own cookies (not the
   gate's or the accounts cookie). Accept that at launch, or use a separate
   domain.

   **Answer.** Decided by Claude for the owner, 2026-12-01, open to
   override: a separate domain bought for apps alone, `<name>.<apps
   domain>`, submitted to the list instead. Four reasons. The list may
   never carry the entry: its maintainers say small projects are "quite
   likely to be declined", ask for more than two years of registration
   left, and say there is "no way to expedite" ([PSL guidelines][psl]).
   Without the entry, one app can set large cookies on `.ageoflever.com`
   that every visitor then sends to `accounts.ageoflever.com`, which can
   make sign-in fail for them until they clear cookies; the accounts
   session cookie is a `__Host-` cookie (`accounts/config/application.rb`),
   so it cannot be overwritten, but it can be crowded out. A harmful shared
   app would be blocked by browser safe-browsing lists under the domain the
   account service and the site use. And an app under `ageoflever.com` is
   same-site with the account service, so browsers send the account
   service's cookies on requests an app's page starts, which leaves the
   account service relying on its own CSRF checks alone; on another domain
   those requests are cross-site. Between apps on the new domain, one app
   can still set cookies that another receives until the entry ships; the
   gate's `__Host-` cookie is safe from that, and the router strips it in
   both directions (HA-14). Cost: a domain's yearly fee. The domain's name
   is the owner's to choose.

5. **Abuse.** Is an abuse report channel needed at launch?

   **Answer.** Decided by Claude for the owner, 2026-12-01, open to
   override: yes, the smallest one, HA-27. An abuse address on the
   marketing site, in the terms, and on the "Waking up" and gate pages; an
   admin who reads a report uses Make private or Take down, which the admin
   page already has ([AD-7](../admin/PRD.md#requirements)), and the admin
   record keeps the action (AD-17). No report form and no automated
   scanning in version 1. Why: a shared app is public content served by
   Leverage's AWS account, and AWS's acceptable use policy applies to it
   ([AWS AUP][aws-aup]; how AWS handles reports about it is unverified); a
   private app reaches only its owner and admins. Cost: the owner, as the
   first admin, reads the mailbox. Wrong if: reports arrive faster than one
   person answers them. The address goes in [DEPLOY.md](../DEPLOY.md) and
   the terms page at build.

6. **Names.** Who chooses `<name>`, how it stays unique, and which names are
   reserved.

   **Answer.** Decided by Claude for the owner, 2026-12-01, open to
   override, as proposed: HA-26. Leverage chooses: the catalog entry's
   short name and four random lowercase letters and digits, such as
   `pocket-to-do-7k2q`, within the 63 characters a DNS label allows. The
   hosting service writes it to the name table only if absent, so two apps
   never share it, and a name is never given out again after its app is
   taken down, so an old link or cookie never reaches someone else's app.
   The suffix means no name needs reserving except the service's own hosts,
   which never carry a suffix. The owner cannot choose or change a name in
   version 1. Cost: names are less friendly. Wrong if: owners want names of
   their own, which then need a reserved list, a check for brand and
   offensive names and a first-come rule.

7. **Analytics.** Whether views come from CloudFront logs or the router,
   and how long they are kept.

   **Answer.** From the router, which already sees every request and knows
   what CloudFront logs cannot: which app answered, and when a request woke
   an app. The router writes one line per request to CloudWatch Logs with
   the app, the status, whether it was a page view, whether it woke the
   app, and a visitor key: the hash of the address and browser with a salt
   that changes weekly, so no address is kept and a visitor counts once a
   week. An hourly job of the hosting service runs a Logs Insights query
   and writes each app's figures. Against [AD-7](../admin/PRD.md#requirements):
   views in the last 7 days, all time and per day for 14 days, wake-ups and
   server errors in the last 7 days, and the last visit come from the
   lines; visitors in the last 7 days are the distinct keys of those days,
   so a visitor whose visits straddle the weekly change counts twice; the
   image's size comes from ECR; and the database's size is read with
   `pg_database_size` only when `ServerlessDatabaseCapacity` shows the
   cluster already awake, never waking it to read. Lines are kept 14 days;
   the figures until the app is taken down. Cost: at about 200 bytes a
   line, a million requests make 0.2 GB of logs, cents a month (unverified
   on the CloudWatch price page). Wrong if: the admin page needs live
   figures, which an hourly fold cannot give.

8. **The routing mechanism** (a CloudFront Function with a key-value store,
   or a router function) and its quotas.

   **Answer.** A router function: one Lambda function outside the VPC,
   behind the one CloudFront distribution, reading the name table in
   DynamoDB with a 60-second cache in memory. A CloudFront Function cannot
   do two things the requirements ask for. It can make at most one network
   call, of at most 1 second and 10 KB ([CloudFront quotas][cf-quotas]), too
   little for HA-14's code exchange, and it cannot wait 5 seconds and then
   answer "Waking up" for HA-17. The router can, and the same code checks
   the gate and the account's state (HA-23) and writes the lines of answer
   7, so routing has one mechanism. CloudFront cannot sign POST requests to
   a function URL with origin access control unless the browser sends the
   body's hash ([Lambda origin access][cf-oac-lambda]), which browsers do
   not, so the router's function URL is public and refuses any request
   without a secret header that CloudFront adds. The name table is DynamoDB
   rather than a database on the shared cluster, so that serving a page,
   even a static one, never wakes the cluster.

   Timeouts, decided by Claude for the owner, 2026-12-01, open to override:
   requests are capped at 60 seconds, the app function's timeout. The
   router answers every request within 30 seconds, HA-17's longest wait;
   CloudFront's origin response timeout is pinned at 45 seconds, above that
   wait and inside its 1 to 120 second range ([CloudFront
   quotas][cf-quotas]), so CloudFront cuts a request only if the router
   itself fails. An app's work goes on after the router answers, up to the
   60 seconds. Other quotas: a buffered answer is at most 6 MB each way
   ([Lambda quotas][lambda-quotas]), hence the 4 MB static file limit and
   the signed redirect in HA-13. The router adds its own cold start to a
   first visit (unverified, spike measurement 1). Wrong if: apps need
   answers over 6 MB, when the router streams them.

9. **The receipt's signing key**: how the local API gets and rotates the
   hosting service's public key.

   **Answer.** The hosting service signs receipts with an asymmetric P-256
   key in AWS KMS whose private half never leaves KMS. Its public key, and
   the public key of the next one, are shipped in the contract, so the
   local API checks a receipt with no call outside the Mac; its one outside
   call stays the workspace grant
   ([Architecture](../ARCHITECTURE.md#api)). Each receipt names its key's
   ID and binds the app's address, the digest, and the action, task and
   workspace IDs that the push grant was asked for, so a receipt for one
   deploy cannot finish another (HA-9). Rotation is planned: a release
   already carries the next key, the hosting service switches to it, and a
   later release adds a new next key. A receipt is checked once, when it is
   recorded, so old receipts need no old keys.

   Threat model: the private key cannot leak, so the threats are the
   service's own. Anyone allowed `kms:Sign` on the key can sign a false
   receipt; the key policy allows `kms:Sign` only to the hosting service's
   deploy role, and CloudTrail records every signature, which a monthly
   check compares with the deploys. Anyone allowed to disable the key or
   schedule its deletion stops every deploy from finishing; the
   organization policy refuses `kms:DisableKey` and
   `kms:ScheduleKeyDeletion` on it except to the break-glass role. If
   `kms:Sign` is misused, the response is to retire the key: the hosting
   service moves to the next key and a release drops the old one, so false
   receipts stay checkable until owners install it, and Mac updates are
   owner-initiated ([ADR 0027](../adr/0027-owner-initiated-mac-updates.md)).
   Cost: $1 a month for each key and $0.15 per 10,000 signatures ([KMS
   pricing][kms-price]). Wrong if: that window is unacceptable, when the
   keys are fetched from the account service at a host fixed in the image,
   a second outside call for the local API.

10. **Prices and wake time.** The costs above are estimates to check against
    AWS's price pages; AWS documents a database resume of up to 15 seconds,
    and others report 30 seconds or more.

    **Answer.** The idle bar holds; the month with apps in use does not
    stay under $50, and that bar is the owner's to confirm.

    The priced model, per month. Lambda, CloudFront, the router and
    DynamoDB cost nothing idle; Lambda bills requests and duration
    ([Lambda pricing][lambda-price]). The paused cluster costs no compute
    ([Aurora auto-pause][aurora-pause]).

    | Item | Idle: 1,000 apps | Realistic: 10 of 1,000 apps used 12 hours a day |
    | --- | --- | --- |
    | ECR images, about 150 MB each, 10 cents per GB-month ([ECR pricing][ecr-price]) | 15 | 15 |
    | Aurora storage, about 10 MB per database (unverified), 10 cents per GB-month ([Aurora pricing][aurora-price]) | 1 | 1 |
    | Aurora compute, 12 hours × 30.4 days × 0.75 ACU average × 12 cents | 0 | 33 |
    | KMS keys (current and next), the secret, the hosted zone, DNS Firewall, router logs | 4 | 4 |
    | Lambda, CloudFront, DynamoDB, the Data API and CloudWatch metric reads for 10 busy apps | 0 | 2 |
    | Total, US dollars | about 20 | about 55 |

    The realistic column assumes the cluster is awake whenever any of the
    10 apps is in use, at 0.5 ACU at least and more just after a resume,
    which AWS's example starts at 2 ACU. At 1 ACU on average it is about
    $65; awake all month at 0.5 ACU it is about $64. So the realistic month
    costs about $55 to $65, above the $50 bar. That is not a silent pass:
    the owner confirms or changes the realistic bar (HA-21).

    Done when 7 is measured in two parts. The model above, per item, is
    checked against a measured sample: 20 idle apps deployed for 7 days
    with cost allocation tags, their per-app costs read from Cost Explorer
    and scaled to 1,000, with the fixed items added; and 7 days of 10 apps
    given scripted visits 12 hours a day, from which the cluster's awake
    hours and average ACU replace the model's guesses.

    Limits per login, so that one app cannot take the cluster's disk or
    time: a database over 1 GB stops accepting its login's connections
    (`CONNECTION LIMIT 0`) until the owner removes the app or an admin
    raises it, with the size read as answer 7 says, so a database can pass
    1 GB until the next reading; `temp_file_limit` is 256 MB, a setting the
    login cannot change in its own session (whether a role setting of it
    can be made through the Data API is spike measurement 4); and
    `statement_timeout` is 25 seconds, which the login can override, so the
    hosting service also ends any of an app's statements still running
    after 60 seconds, from a job that runs each minute only while
    `ServerlessDatabaseCapacity` shows the cluster awake.

    On wake time, AWS's page says the resume "might be approximately 15
    seconds", and after more than 24 hours paused the instance can be in "a
    deeper sleep" taking "30 seconds or longer" ([Aurora
    auto-pause][aurora-pause]). Few apps means the cluster often sleeps that
    long, so Done when 3 names that case and the spike measures it. If the
    deep wake misses the bar, the hosting service connects to the cluster
    once a day, which costs about $1 a month (unverified until the spike
    shows how long a wake stays up).

    A second risk is Lambda's: a VPC function idle long enough becomes
    Inactive, its next invocation fails, and it can take minutes to come
    back ([Lambda VPC][lambda-vpc], [function states][lambda-states]).
    Whether that still happens when other functions share its network
    interface is unverified and cannot be measured in a day. The hosting
    service therefore invokes every app once a week, all in one window of
    an hour, with an event that the Web Adapter passes to the app's events
    path ([Lambda Web Adapter][lwa]). The generated stack answers that path
    without touching the database, and connects to its database only when a
    request first needs it and never migrates when it starts (HA-2), so
    neither the start nor the invoke wakes the cluster. The earlier answer
    relied on the adapter's readiness check alone, which only covers the
    start; spike measurement 12 checks the whole invoke. For other methods,
    HA-17 waits 30 seconds before answering 503, so that a slow write is not
    reported failed while it may still finish. Wrong if: the spike's five
    cold wakes miss 30 seconds, which reopens the runtime as the build order
    says.

11. **Binding Submit to the reviewed work.** Builders submit through the API
    and MCP, so the Mac app may not see Submit; an immutable snapshot of the
    folder should be bound to the accepted submission and built from.

    **Answer.** The server, which sees every Submit, asks the helper for the
    snapshot (HA-4). The helper copies the work folder into the support
    folder with an APFS clone, which takes little time or space, makes it
    read-only and hashes a canonical archive of it. The server records the
    hash with the submission and offers review only once it is there, with
    the snapshot as the review's work reference, so the reviewer and the
    build read the same bytes. The build checks the hash again before it
    starts (HA-5). A snapshot that cannot be taken, because the helper is
    not running, the folder is missing or the copy fails, holds the task
    with its own reason, `snapshot_failed`, not `build_unavailable`, since
    the owner's way out differs: Try again, or Waive, which waives the
    deploy and lets the review go on with the work folder. Cost: one more
    helper request kind, one command and one hold reason. Risk: a builder
    that keeps writing after Submit can put those writes in the snapshot,
    but they are then reviewed; and a reviewer that is not on the owner's
    Mac cannot read the snapshot's path, as it cannot read the work folder
    today. Wrong if: work references that are not local folders become
    deployable, which version 1 excludes.

12. **Lock and open apps.** Turning Share off still admits an owner's
    existing gate cookie; hosting needs an account-level disabled state,
    checked on access and on deploy.

    **Answer.** Yes, HA-23. The account's state is copied into every name
    table entry of its apps, so the router checks it on each request at no
    extra cost, within the 60-second cache of HA-15. Lock sets it to
    disabled through the admin API, besides turning Share off as AD-12
    says; the gate cookie lasts at most 12 hours and carries the app's gate
    generation, which the hosting service raises on Make private and on
    Lock to end every cookie for that app at once. The app never sees the
    gate cookie and cannot set one of that name (HA-14). Push grants, and
    each deploy step, check the state. Cost: one admin API call per Lock and
    Unlock. Wrong if: other account states, such as an unpaid plan, must
    close apps; the limit is the same for every account today, so none
    does.

13. **Deletion and teardown order.** Account deletion needs a durable
    teardown request that survives a hosting outage and fences late deploys.

    **Answer.** HA-24. The account service writes a teardown request row in
    the deletion's transaction and its worker delivers it, as it delivers
    mail requests today (`accounts/app/models/account_mail_request.rb`),
    retrying until the hosting service answers that it has the request.
    Lock and Unlock reach the hosting service the same way, so a hosting
    outage delays them but does not lose them. The hosting service marks
    the account as being torn down before anything else, so a push grant
    issued earlier is refused at its next step and no receipt is signed.
    Then it removes each app's route first, so nothing is served, then the
    function, database and login, image and files, each step safe to repeat.

    Roles: the web task role of
    [ADR 0028](../adr/0028-host-the-account-service-with-a-web-task-role.md)
    gains the right to call the hosting admin API for the admin page's
    reads, Make private and Take down; the worker role gains the right to
    call it for account states and teardowns. ADR 0028 says the worker's
    role sends mail and nothing else and the web role reaches only the
    profile-image bucket, so both scopes change, which needs an ADR
    superseding ADR 0028 at build. Wrong if: deletion must be confirmed to
    the owner only after the apps are gone, which today it is not.

14. **Updating an app at the limit.** The limit should reserve capacity by
    app, so an owner at 1 can deploy a new version, and a failed update must
    not tear down the live version's database.

    **Answer.** Yes, HA-18 and HA-11. An app belongs to the task that first
    deployed it, and a later deploy of the same task, after Return for
    rework or Retry deploy, updates it without another place. A new version
    runs as a new function version beside the live one, and the router moves
    to it only after its health check passes, so a failed update leaves the
    live version serving. Each app has one ECR repository of its own, which
    keeps the live digest and, while a new version runs beside it, the
    previous one: deleting an image that a function version uses makes that
    function Inactive ([function states][lambda-states]), so the hosting
    service deletes the previous version first and its image after. Waive
    removes only what that deploy created; the database stays. A different
    task makes a new app and needs a place. Risk: a migration that the new
    version ran before failing stays applied, and the live version may not
    read the changed schema; the deployable prompts ask for migrations that
    only add. Wrong if: an owner needs to update an app from a new task,
    which needs a way to name the app and is not in version 1.

15. **Service credential** between the account service and the hosting
    service across the two AWS accounts.

    **Answer.** AWS roles, no shared secret. The hosting admin API is a
    function URL with IAM authentication whose policy allows only the
    account service's web task role and worker role (answer 13), which sign
    their calls with Signature Version 4. The other way, the hosting service
    signs an `sts:GetCallerIdentity` request with its own role and sends it
    with each call; the account service sends it on to AWS STS and accepts
    the call only if the role named in the answer is the hosting service's,
    the pattern HashiCorp Vault's AWS authentication uses ([Vault AWS
    auth][vault-aws], not reread for this answer). Two bindings keep the
    signed request from being replayed elsewhere: it includes a header
    naming the account service as its audience, among the signed headers,
    which the account service requires; and the account service sends it
    only to the pinned regional endpoint `sts.us-east-1.amazonaws.com`, with
    `us-east-1` in the signature's scope, never to a host or region the
    request names. Those calls are the code exchange of HA-14, the limit,
    and the check of a hosted session that a Mac presents for a push grant.
    Cost: no secret to store or rotate; a few lines in each service. Risk:
    an STS outage stops those calls. Wrong if: the account service cannot
    reach STS from its network, when a secret in Secrets Manager, readable
    across the two accounts through a customer-managed KMS key ($1 a month),
    takes its place.

## Changes to the main PRD at acceptance

When the owner accepts this proposal, these change in the
[main PRD](../PRD.md) and the contract's registry, in the same pull request
as the code that needs them:

- **FR-029 and the Imaginarium.** A deployable entry names its stack and
  the optional outward action Deploy a live app (HA-1); IM-23 likewise.
- **Task states and steps.** The step table gains Record work snapshot,
  Record image digest, Record deploy receipt and Retry deploy, with their
  callers, hooks and events; Submit of a deployable task asks for the
  snapshot, and the review is offered only after it is recorded (HA-4).
- **Action states.** A new state, `awaiting_build`, between the review
  passing and `action.requested` (HA-5); the helper becomes an allowed
  caller of Start action and Stop action for Deploy a live app (HA-8,
  HA-11).
- **Hold reasons.** The fixed list grows from sixteen to nineteen with
  `snapshot_failed` (HA-4), `build_unavailable` (HA-6) and `deploy_failed`
  (HA-11), each with its row in the Holds table and its Needs you item:
  Try again and Waive for a failed snapshot, what to start and Waive for a
  build that cannot start, Try again and Waive for a failed deploy.
- **Helper request kinds.** The snapshot and the build (HA-4, HA-5).
- **Reviewer access.** The review's work reference is the snapshot's path,
  readable by seats on the owner's Mac only, as the work folder is today
  (answer 11).
- **Terms.** Live app, apps domain, snapshot and receipt, if the Terms table
  takes them.
- **The admin page.** AD-4's Apps column and AD-7's app page read from the
  hosting service's admin API (HA-19).

## Sources

Read on 1 December 2026.

[aurora-pause]: https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2-auto-pause.html
[aurora-capacity]: https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2.setting-capacity.html
[aurora-price]: https://aws.amazon.com/rds/aurora/pricing/
[lambda-vpc]: https://docs.aws.amazon.com/lambda/latest/dg/configuration-vpc.html
[lambda-source-arn]: https://docs.aws.amazon.com/lambda/latest/dg/permissions-source-function-arn.html
[lambda-reserved]: https://docs.aws.amazon.com/lambda/latest/dg/configuration-concurrency.html
[lambda-quotas]: https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html
[lambda-states]: https://docs.aws.amazon.com/lambda/latest/dg/functions-states.html
[lambda-price]: https://aws.amazon.com/lambda/pricing/
[lwa]: https://github.com/awslabs/aws-lambda-web-adapter
[cf-quotas]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/cloudfront-limits.html
[cf-oac-lambda]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda.html
[cf-oac-lambda-web]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda-web.html
[ecr-price]: https://aws.amazon.com/ecr/pricing/
[kms-price]: https://aws.amazon.com/kms/pricing/
[psl]: https://github.com/publicsuffix/list/wiki/Guidelines
[aws-aup]: https://aws.amazon.com/aup/
[vault-aws]: https://developer.hashicorp.com/vault/docs/auth/aws
