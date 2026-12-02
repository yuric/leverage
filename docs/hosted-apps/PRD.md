# Hosted apps

Status: Proposed on 1 December 2026 in an office hours session with the
maintainer, for eng review. On 1 December 2026 the owner decided to include
Hosted apps in this build. The [proposed answers](#proposed-answers) to its
open questions, the requirement changes they make and
[ADR 0029](../adr/0029-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
are a proposal awaiting the owner's acceptance. Nothing here is accepted
into the [main PRD](../PRD.md) yet. The `HA-` IDs refer to this proposal. It
needs the [admin page](../admin/PRD.md) first.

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

- **Scope.** Tasks from Imaginarium prompts that declare a deployable stack
  come first. Any task follows in a later version.
- **Access.** An app is private behind its owner's Leverage sign-in until
  the owner turns on Share, which makes a public link.
- **Limit and cost.** Every verified account, free or paid, may have a
  number of live apps set on the admin page, 1 by default. Apps sleep when
  nobody uses them.
- **Where it runs.** A new AWS Organization for Leverage. The account
  service's AWS account joins it, and every owner's apps run in one shared,
  new member account, not one per owner. Apps live at
  `<name>.apps.ageoflever.com`.
- **Runtime.** The app's container image runs on AWS Lambda with the Lambda
  Web Adapter, one function per app. The database is Aurora Serverless v2
  PostgreSQL scaling to 0 capacity, one database per app. A Fargate service
  per app was costed at about $270 a month for 1,000 idle apps against about
  $25 for Lambda, mostly load balancers and their addresses, and was
  rejected. Apps are therefore stateless HTTP apps: no websockets, no work
  between requests, no request over 15 minutes.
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

## Requirements

HA-3 to HA-6, HA-9, HA-11 to HA-13, HA-15, HA-17 to HA-21 changed, and HA-23
and HA-24 were added, with the [proposed answers](#proposed-answers). Each
change names its question.

| ID | Requirement |
| --- | --- |
| HA-1 | FR-029 changes: every catalog entry still runs on the owner's Mac with no account or cloud service; a deployable entry also names its stack, static site or web app with PostgreSQL, and the optional outward action Deploy a live app, which the owner can waive. IM-23 changes the same way. |
| HA-2 | A deployable entry's prompt tells the agent to write the stack's manifest: the stack, the port, the health check path and, for the web app, that it needs a database. Leverage generates the Dockerfile for each stack from the manifest. A missing or invalid manifest fails the build with a plain reason. |
| HA-3 | The deploy builds only from a local folder. The helper resolves the task's work reference; for an Imaginarium task it is the app's per-task work folder. A reference that is not an existing local folder refuses the deploy with a plain reason. The server still never opens it. (Question 11: the helper, not the Mac app, resolves it.) |
| HA-4 | When a builder submits a task whose entry is deployable, through any client, the server asks the helper, through a new helper request kind, to snapshot the work folder. The helper makes a read-only copy in the support folder and calls a new command, Record work snapshot (caller: the helper), with the copy's SHA-256 content hash, which the server records on the submission. Review is not offered until the snapshot is recorded, and the review's work reference is the snapshot. (Question 11.) |
| HA-5 | When the review passes, the task enters Finishing and Deploy a live app waits in a new action state, `awaiting_build`, instead of being requested at once. The helper builds the image from the snapshot through a new helper request kind, refuses if the snapshot's hash differs from the one recorded at Submit, and calls a new command, Record image digest (caller: the helper, acting as the app), which stores the digest and then runs `action.requested`. |
| HA-6 | If the snapshot or the build cannot start (the Mac app is closed, or Docker is not running), the task holds with a new reason, `build_unavailable`, and a Needs you item says what to start. The snapshot or build retries when the app next runs. (Question 11 adds the snapshot.) |
| HA-7 | Deploy a live app always goes to the owner (`owner_approval`). The approval shows and binds the image digest; the hosting service runs only that digest. |
| HA-8 | The helper, acting as the app, carries the action out, not the builder seat. It announces Start action (the helper becomes an allowed caller for this action) when the hosting service issues a push grant for that one image, valid for minutes, then pushes. The hosting service creates the function, database and route and runs the health check. |
| HA-9 | The hosting service returns a signed receipt naming the app's address and the digest it answers with. A new command, Record deploy receipt (caller: the helper), checks the signature against the hosting service's public keys shipped in the contract, and the digest, and reports the action done. A builder's report alone does not finish it. (Question 9 adds where the keys come from.) |
| HA-10 | The builder's fresh Finishing lease excludes Deploy a live app, and a task whose only open action is a deploy grants no builder lease. |
| HA-11 | A build failure, before Start action, lets the helper stop the action (`action_stopped`, the helper becomes an allowed caller of Stop action for it) with the usual choices, including Return for rework. A failure after Start action holds the task with a new reason, `deploy_failed`, and a Needs you item offers Try again and Waive. Try again is a new command, Retry deploy (caller: the owner), which closes the hold and deploys the same digest under the same approval. Waive tears down only what that deploy created: an earlier version of the same app that is live stays, with its database. (Question 14 adds the last sentence's limit.) |
| HA-12 | Each app gets a database and a database login of its own on the shared cluster, created at its first deploy and kept across later deploys of the same app. The login owns only its database, is the only role allowed to connect to it, has a connection limit, and has its idle sessions closed after 60 seconds. Taking the app down deletes both. (Questions 1 and 2 add the login.) |
| HA-13 | One CloudFront distribution with a wildcard certificate serves `*.apps.ageoflever.com`. A router function in the apps account, outside the apps' network, picks the app by host from a name table, checks access, and invokes the app's function or, for a static site, answers with its files from S3 (no function and no database). A static file over 4 MB is answered with a redirect to an S3 address signed for one minute. (Question 8 makes the router a function.) |
| HA-14 | A visitor without a valid gate cookie is sent to `accounts.ageoflever.com`, which, when the signed-in account owns the app or is an admin ([AD-7](../admin/PRD.md#requirements)), sends them back with a one-time code valid for seconds. The router exchanges the code with the account service, server to server, and sets a `__Host-` cookie for that one app host. An admin's open is recorded. With Share on, the router lets anyone in. `apps.ageoflever.com` is submitted to the Public Suffix List. |
| HA-15 | App responses are not cached at the edge, and the router reads the name table, which also carries the owning account's state (HA-23), with at most a 60-second cache, so turning Share off or locking the account takes effect within one minute. (Question 12 adds the account's state.) |
| HA-16 | The task page shows a Live app card in these states: building, waiting for approval (with the digest, Approve deploy, Waive and the apps it uses), putting it online, live and private (Open, Copy, a QR code, Share off, Remove app, apps used), shared (Copy link, Share on), no app left, failed before start (Return for rework, Waive), and failed after start (Try again, Waive). |
| HA-17 | An app that nobody uses costs no compute. If an app has not answered a GET or HEAD request within 5 seconds, a page visit gets a "Waking up" page that retries on its own, and any other GET or HEAD gets 503 with Retry-After, never HTML. A request with any other method waits up to 30 seconds and then gets 503 with Retry-After, so that a slow write is not reported failed while it may still finish. (Question 10 adds the other methods.) |
| HA-18 | The hosting service enforces the live apps limit from the admin page ([AD-16](../admin/PRD.md#requirements)) by app, not by deploy: an app holds a place from its first push grant until it is taken down or its failed first deploy is waived, and a later deploy from the same task updates that app without another place. The hosting service refuses a push grant for a new app over the limit. A lowered limit leaves running apps alone and refuses new apps until the account is under it. (Question 14.) |
| HA-19 | The hosting service owns app records and figures. It offers the account service an admin API, called with a service credential, to list an account's apps, read an app's figures, make an app private, take it down, set an account's state (HA-23) and tear an account down (HA-24), and it reads the live apps limit from the account service. Accounts are identified by the hosted account ID. Both directions authenticate with the calling service's AWS role, with no shared secret. (Questions 12, 13 and 15.) |
| HA-20 | The router writes one line per request, with no IP address in it, and the hosting service folds the lines each hour into each app's daily views, visitors, wake-ups and server errors for the admin page. The lines are kept 14 days; the daily figures are kept until the app is taken down. (Question 7.) |
| HA-21 | 1,000 idle apps cost under $50 a month. That rules out a NAT gateway, VPC interface endpoints, RDS Proxy and a Secrets Manager secret per app; per-app database credentials go in the function's encrypted environment. (Question 1 adds the interface endpoints.) |
| HA-22 | Apps are walled off from each other: an app cannot reach another app's function or network; it has no outbound internet; its code runs with no AWS permissions; and its database login reaches only its own database, with no grants on any other. |
| HA-23 | The hosting service keeps a state for each account: active, disabled or being torn down. The account service sets it to disabled when the account is locked ([AD-12](../admin/PRD.md#requirements)) and back to active on Unlock. The router refuses every request to a disabled account's apps, whatever cookie it carries, and the hosting service refuses push grants and deploys for it. (Question 12.) |
| HA-24 | Deleting a hosted account writes a teardown request in the account service's database in the same transaction, and the account service's worker sends it to the hosting service until the hosting service confirms it. The hosting service first marks the account as being torn down, which refuses new grants and stops any deploy in progress at its next step, then removes each app's route, function, database, image and files. (Question 13.) |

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
7. 1,000 idle apps cost under $50 a month on the apps account's bill
   (HA-21).
8. With two apps of two accounts deployed, each app's code fails to reach
   the other app, the internet, any AWS API, and the other app's database
   (HA-22).
9. Within a minute of locking an account, its owner's existing gate cookie
   no longer opens its app; an account deleted while the hosting service
   cannot be reached has no app, database or image left once it can
   (HA-23, HA-24).

## Build order

1. The spike in [The spike](#the-spike). The bar is a wake under 30
   seconds in 5 of 5 cold wakes and in the wake after more than 24 hours;
   otherwise the runtime is reconsidered.
2. [ADR 0029](../adr/0029-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
   for the hosting service, then the AWS Organization, its management
   account and the apps member account as CloudFormation under
   `infra/hosted-apps/`, with the Lambda concurrency quota raised for the
   apps' reserved concurrency (question 2).
3. The manifest formats, the Dockerfiles and two deployable Imaginarium
   entries.
4. The hosting service: push grants, functions, databases, the router,
   the gate, Share, receipts, account states, teardown and the admin API.
5. The server's new action state, hold reasons and commands, among them
   Record work snapshot.
6. The Mac side: the snapshot at Submit, build and push, the Live app card.
7. The account service: the calls of HA-19, the teardown request of HA-24
   and the hosted session checks the hosting service asks for.

## The spike

The spike answers what reading cannot: wake times, and whether the walls
and the database setup work as answered below. The maintainer runs it, in a
sandbox account in us-east-1, never the account service's account. Nothing
in it is kept.

Resources:

- A VPC with two private subnets in two Availability Zones, no internet
  gateway, no NAT gateway and no VPC endpoints. Security group `apps` allows
  outbound TCP 5432 to security group `db` only; `db` allows inbound TCP
  5432 from `apps` only. A Route 53 Resolver DNS Firewall rule group allows
  only the cluster's endpoint names and blocks every other name.
- An Aurora PostgreSQL cluster, version 17.4 or later (auto-pause needs
  16.3 or later, the Data API 17.4 or later in this version line), with one
  `db.serverless` writer, minimum 0 ACU, maximum 4 ACU, 300 seconds until
  auto-pause, the Data API on, and its administrator password in Secrets
  Manager.
- Two databases and logins made through the Data API as in
  [answer 1](#proposed-answers), `app_a` and `app_b`.
- One ECR repository, and the image of a small to-do web app with
  PostgreSQL, built on a Mac for `linux/arm64` with the Lambda Web Adapter,
  readiness check over TCP, pushed with a 15-minute role session scoped to
  that repository.
- Two Lambda functions from that image, arm64, 512 MB, 60-second timeout,
  reserved concurrency 2, in the two subnets with security group `apps`, an
  execution role allowing only their own logs, one for each database.
- A router function, not in the VPC, with a function URL that checks a
  secret header, behind a CloudFront distribution on its default
  `cloudfront.net` name.

Measurements:

1. Five cold wakes: with the cluster paused (`ServerlessDatabaseCapacity`
   at 0) and no warm function, time a page visit from the request to the
   first byte of the app's answer, and note when "Waking up" showed.
2. One wake after the cluster has been paused more than 24 hours, the
   "deeper sleep" AWS describes ([Aurora auto-pause][aurora-pause]).
3. That the cluster pauses within 10 minutes of the last request while
   the functions' environments are still warm, which tests the 60-second
   idle session timeout of answer 2.
4. That `CREATE ROLE`, `CREATE DATABASE`, `REVOKE` and `ALTER ROLE ... SET`
   all run through the Data API without a transaction.
5. From `app_a`'s code: an HTTPS request to a public address, a DNS lookup
   of a public name, a call to any AWS API (`sts:GetCallerIdentity`), a
   TCP connection to `app_b`'s function and a connection to `app_b`'s
   database with `app_a`'s login. All five must fail.
6. The image's compressed size in ECR, which drives the idle cost
   (answer 10).
7. That an invocation the router stops waiting for at 5 seconds still runs
   to its end, so the next visit finds the app awake.

Cost of a day, from the price pages: Aurora at about 2 ACU awake for 3
hours of tests is about $0.72 at $0.12 per ACU-hour ([Aurora
pricing][aurora-price]), and the resume in AWS's own example starts at 2
ACU; storage, Lambda, ECR, CloudFront, DNS Firewall, the Data API and logs
come to cents; the secret is $0.40 a month, prorated. A day costs under
$3, and leaving the paused cluster a second day for measurement 2 adds
cents. A cluster left at a 0.5 ACU minimum by mistake costs $1.44 a day.
Delete the stack, the repository and the secret afterwards.

## Proposed answers

Each question keeps its text. The answer gives the choice, why, the cost or
risk, and what would make it wrong. Prices are us-east-1 list prices read
on 1 December 2026. A fact marked unverified was not confirmed on an AWS
page and is a spike measurement or a check at build.

1. **How the walls of HA-22 are built**: network placement of the app
   functions without a NAT gateway, and how each app's database login is
   created and limited.

   **Answer.** All app functions attach to two private subnets of one VPC
   that has no internet gateway, NAT gateway or VPC endpoint, with one
   shared security group whose only outbound rule is TCP 5432 to the
   cluster's security group. A function attached to a VPC reaches only what
   the VPC reaches ([Lambda VPC][lambda-vpc]), so this gives no outbound
   internet and no route to any AWS API. One shared group also means one
   network interface per subnet for all apps, since Lambda shares them by
   subnet and group ([Lambda VPC][lambda-vpc]). A Route 53 Resolver DNS
   Firewall rule group allows only the cluster's endpoint names, which
   closes DNS lookups as a way out. Apps have no function URL; only the
   router's role may invoke them. The apps share one execution role that
   allows writing their logs, with AWS's suggested deny on the network
   interface actions when the call comes from function code
   ([source function ARN][lambda-source-arn]). Function code could still
   use the role's log permission, but it has no network path to any AWS
   endpoint. Each database login is made by the hosting service through
   the RDS Data API with the cluster's administrator secret:
   `CREATE ROLE app_<id> LOGIN PASSWORD ... CONNECTION LIMIT 5`,
   `CREATE DATABASE app_<id> OWNER app_<id>`, `REVOKE ALL ON DATABASE
   app_<id> FROM PUBLIC`, and, once per cluster, `REVOKE CONNECT` on
   `postgres` and `template1` from `PUBLIC`. The login is not a member of
   `rds_superuser` and has no `CREATEDB` or `CREATEROLE`.

   Cost and risk: DNS Firewall is about $0.60 per million queries (from a
   re:Post answer, unverified on the price page); idle apps make none.
   Every login can still read the names of other databases and roles in
   the shared catalogs, so names carry an opaque ID and nothing about the
   owner. Whether the Data API runs `CREATE DATABASE` outside a
   transaction is unverified (spike measurement 4). Wrong if: an app ever
   needs to call a service outside AWS or an AWS API, which version 1
   excludes.

2. **Database connections from Lambda** within the cost bar: a connection
   limit on each app's database login, or another Postgres-protocol option.
   The RDS Data API would change the stack and break parity with the Mac.

   **Answer.** Plain Postgres connections, bounded at three levels. Each app
   function has a reserved concurrency of 2, which caps it at two
   environments and costs nothing ([reserved concurrency][lambda-reserved]);
   the generated stack opens one connection per environment; and the login
   has `CONNECTION LIMIT 5`, which leaves room for environments being
   replaced. The login also has `idle_session_timeout` set to 60 seconds,
   so the server closes a connection held by a frozen, warm environment:
   while any user connection is open, Aurora does not pause
   ([Aurora auto-pause][aurora-pause]). The generated stack reconnects on
   its next request. RDS Proxy is ruled out twice: it costs money while idle
   and it keeps the cluster from pausing ([Aurora auto-pause][aurora-pause]).
   The Data API stays for the hosting service's own statements only.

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
   pricing][aurora-price]), which confirms the figure. Splitting does not
   lower that cost: each extra cluster that wakes adds its own. A maximum
   of 4 ACU bounds the worst month at about $350, and a CloudWatch alarm on
   `ServerlessDatabaseCapacity` tells the maintainer when the cluster stays
   above its minimum. A busy app slows the others; the connection limits of
   answer 2 keep one app from taking all connections. Wrong if: one app
   keeps the cluster busy for days, when it moves to a cluster of its own,
   or more than about a few thousand databases make one cluster slow to
   resume (unverified, not measured).

4. **Cookies before the Public Suffix List entry ships.** Until browsers
   carry it, an app can set cookies for `.apps.ageoflever.com` and
   `.ageoflever.com`, which can affect other apps' own cookies (not the
   gate's or the accounts cookie). Accept that at launch, or use a separate
   domain.

   **Answer (owner's call).** Proposed: a separate domain for apps, bought
   for them alone, such as `<name>.<apps domain>`, and submit that domain to
   the list instead. Three reasons. The list may never carry the entry:
   its maintainers say small projects are "quite likely to be declined",
   ask for more than two years of registration left, and say there is "no
   way to expedite" ([PSL guidelines][psl]). Without the entry, one app can
   set large cookies on `.ageoflever.com` that every visitor then sends to
   `accounts.ageoflever.com`, which can make sign-in fail for them until
   they clear cookies; the accounts session cookie is a `__Host-` cookie
   (`accounts/config/application.rb`), so it cannot be overwritten, but it
   can be crowded out. And a harmful shared app would be blocked by browser
   safe-browsing lists under the domain the account service and the site
   use. Between apps on the new domain, one app can still set cookies that
   another receives until the entry ships; the gate's `__Host-` cookie is
   safe from that. Cost: a domain's yearly fee. Wrong if: the owner prefers
   `apps.ageoflever.com` for the name and accepts both risks at launch; then
   HA-13 and HA-14 stay as written. If accepted, HA-13, HA-14 and the
   decision "Where it runs" name the new domain.

5. **Abuse.** Is an abuse report channel needed at launch?

   **Answer (owner's call).** Proposed: yes, the smallest one. An abuse
   address on the marketing site, in the terms, and as a link on the
   "Waking up" page and the gate's redirect page; an admin who reads a
   report uses Make private or Take down, which the admin page already has
   ([AD-7](../admin/PRD.md#requirements)), and the admin record keeps the
   action (AD-17). No report form and no automated scanning in version 1.
   Why: a shared app is public content served by Leverage's AWS account,
   and AWS's acceptable use policy applies to it ([AWS AUP][aws-aup]; how
   AWS handles reports about it is unverified); a private app reaches only its owner and
   admins. Cost: the owner, as the first admin, reads the mailbox. Wrong if:
   reports arrive faster than one person answers them. If accepted, the
   address goes in [DEPLOY.md](../DEPLOY.md) and the terms page.

6. **Names.** Who chooses `<name>`, how it stays unique, and which names are
   reserved.

   **Answer (owner's call).** Proposed: Leverage chooses. The name is the
   catalog entry's short name and four random lowercase letters and
   digits, such as `pocket-to-do-7k2q`, within the 63 characters a DNS
   label allows. The hosting service writes it to the name table only if
   absent, so two apps never share it, and a name is never given out again
   after its app is taken down, so an old link or cookie never reaches
   someone else's app. The suffix means no name needs reserving except the
   service's own hosts, which never carry a suffix. The owner cannot choose
   or change a name in version 1. Cost: names are less friendly. Wrong if:
   owners want names of their own, which then need a reserved list, a
   check for brand and offensive names and a first-come rule. If accepted,
   it becomes a requirement under HA-13.

7. **Analytics.** Whether views come from CloudFront logs or the router,
   and how long they are kept.

   **Answer.** From the router, which already sees every request and knows
   what CloudFront logs cannot: which app answered, and when a request woke
   an app. The router writes one line per request to CloudWatch Logs with
   the app, the status, whether it was a page view, whether it woke the
   app, and a visitor key, the hash of the address and browser with a salt
   that changes daily, so no address is kept. An hourly job of the hosting
   service runs a Logs Insights query and writes each app's daily figures.
   Lines are kept 14 days; daily figures until the app is taken down. That
   covers AD-7's 14 days of views and its all-time count. Cost: at about 200
   bytes a line, a million requests make 0.2 GB of logs, cents a month
   (unverified on the CloudWatch price page). Wrong if: the admin page needs
   live figures, which an hourly fold cannot give.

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

   Quotas: a buffered answer is at most 6 MB each way ([Lambda
   quotas][lambda-quotas]), hence the 4 MB static file limit and the
   signed redirect in HA-13; the router's 60-second timeout caps any
   request at 60 seconds, shorter than the 15 minutes the session allowed;
   CloudFront's origin response timeout can be set between 1 and 120
   seconds ([CloudFront quotas][cf-quotas]). The router adds its own cold start to
   a first visit (unverified, spike measurement 1). Wrong if: apps need
   answers over 6 MB, when the router streams them.

9. **The receipt's signing key**: how the local API gets and rotates the
   hosting service's public key.

   **Answer.** The hosting service signs receipts with an asymmetric P-256
   key in AWS KMS whose private half never leaves KMS. Its public key, and
   the public key of the next one, are shipped in the contract, so the
   local API checks a receipt with no call outside the Mac; its one outside
   call stays the workspace grant
   ([Architecture](../ARCHITECTURE.md#api)). Each receipt names its key's
   ID. Rotation is planned: a release already carries the next key, the
   hosting service switches to it, and a later release adds a new next
   key. A receipt is checked once, when it is recorded, so old receipts
   need no old keys. Cost: $1 a month for each key and $0.15 per 10,000
   signatures ([KMS pricing][kms-price]). Risk: if a key leaks, receipts
   stay forgeable until owners install the release without it, and Mac
   updates are owner-initiated
   ([ADR 0027](../adr/0027-owner-initiated-mac-updates.md)). Wrong if: that
   window is unacceptable, when the keys are fetched from the account
   service at a host fixed in the image, a second outside call for the
   local API.

10. **Prices and wake time.** The costs above are estimates to check against
    AWS's price pages; AWS documents a database resume of up to 15 seconds,
    and others report 30 seconds or more.

    **Answer.** The costs hold: 1,000 idle apps come to about $20 a month,
    under the $50 bar. Lambda, CloudFront, the router and DynamoDB cost
    nothing idle; Lambda bills requests and duration
    ([Lambda pricing][lambda-price]). The paused cluster costs no compute,
    only storage at $0.10 per GB-month ([Aurora auto-pause][aurora-pause],
    [Aurora pricing][aurora-price]); 1,000 small databases at about 10 MB
    each come to about $1 (the size of an empty database is unverified).
    The largest item is the images, which ECR stores at 10 cents per
    GB-month ([ECR pricing][ecr-price]), so 1,000 images of about 150 MB come to
    about $15 (the size is spike measurement 6). The KMS key, the
    administrator secret, the hosted zone and logs add a few dollars.
    Keeping only the live digest of each app, and slim base images in the
    generated Dockerfiles, hold the image cost down.

    On wake time, AWS's page says the resume "might be approximately 15
    seconds", and after more than 24 hours paused the instance can be in "a
    deeper sleep" taking "30 seconds or longer" ([Aurora
    auto-pause][aurora-pause]). Few apps means the cluster often sleeps that
    long, so Done when 3 now names that case and the spike measures it. If
    the deep wake misses the bar, the hosting service connects to the
    cluster once a day, which costs about $1 a month (about 0.3 ACU-hours a
    day, unverified until the spike shows how long a wake stays up). A
    second risk is Lambda's: a VPC function idle long enough becomes
    Inactive, its next invocation fails, and it can take minutes to come
    back ([Lambda VPC][lambda-vpc], [function states][lambda-states]).
    Whether that still happens when other functions share its network
    interface is unverified and cannot be measured in a day; the hosting
    service therefore invokes each app with an event once a week, which the
    Web Adapter's TCP readiness check answers without touching the database
    ([Lambda Web Adapter][lwa]). For other methods, HA-17 now waits 30
    seconds before answering 503, so that a slow write is not reported
    failed while it may still finish. Wrong if: the spike's five cold wakes
    miss 30 seconds, which reopens the runtime as the build order says.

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
    starts (HA-5). If the helper is not running, the task holds with
    `build_unavailable` until it is (HA-6). Cost: one more helper request
    kind and one command. Risk: a builder that keeps writing after Submit
    can put those writes in the snapshot, but they are then reviewed. Wrong
    if: work references that are not local folders become deployable, which
    version 1 excludes.

12. **Lock and open apps.** Turning Share off still admits an owner's
    existing gate cookie; hosting needs an account-level disabled state,
    checked on access and on deploy.

    **Answer.** Yes, HA-23. The account's state is copied into every name
    table entry of its apps, so the router checks it on each request at no
    extra cost, within the 60-second cache of HA-15. Lock sets it to
    disabled through the admin API, besides turning Share off as AD-12
    says; the gate cookie lasts at most 12 hours and carries the app's gate
    generation, which the hosting service raises on Make private and on
    Lock to end every cookie for that app at once. Push grants, and each
    deploy step, check the state. Cost: one admin API call per Lock and
    Unlock. Wrong if: other account states, such as an unpaid plan, must
    close apps; the limit is the same for every account today, so none
    does.

13. **Deletion and teardown order.** Account deletion needs a durable
    teardown request that survives a hosting outage and fences late deploys.

    **Answer.** HA-24. The account service writes a teardown request row in
    the deletion's transaction and its worker delivers it, as it delivers
    mail requests today (`accounts/app/models/account_mail_request.rb`),
    retrying until the hosting service answers that it has the request.
    The hosting service marks the account as being torn down before
    anything else, so a push grant issued earlier is refused at its next
    step and no receipt is signed. Then it removes each app's route first,
    so nothing is served, then the function, database and login, image and
    files, each step safe to repeat. Cost: the worker's role gains
    permission to call the hosting admin API, which changes what
    [ADR 0028](../adr/0028-host-the-account-service-with-a-web-task-role.md)
    says the worker may do and needs a superseding ADR at build. Wrong if:
    deletion must be confirmed to the owner only after the apps are gone,
    which today it is not.

14. **Updating an app at the limit.** The limit should reserve capacity by
    app, so an owner at 1 can deploy a new version, and a failed update must
    not tear down the live version's database.

    **Answer.** Yes, HA-18 and HA-11. An app belongs to the task that first
    deployed it, and a later deploy of the same task, after Return for
    rework or Retry deploy, updates it without another place. A new version
    runs as a new function version beside the live one, and the route moves
    to it only after its health check passes, so a failed update leaves the
    live version serving. Waive removes only what that deploy created; the
    database stays. A different task makes a new app and needs a place.
    Risk: a database migration that the new version ran before failing
    stays applied, and the live version may not read the changed schema;
    the deployable prompts ask for migrations that only add. Wrong if: an
    owner needs to update an app from a new task, which needs a way to name
    the app and is not in version 1.

15. **Service credential** between the account service and the hosting
    service across the two AWS accounts.

    **Answer.** AWS roles, no shared secret. The hosting admin API is a
    function URL with IAM authentication whose policy allows only the
    account service's web task role and worker role, which sign their calls
    with Signature Version 4. The other way, the hosting service signs an
    `sts:GetCallerIdentity` request with its own role and sends it with each
    call; the account service sends it on to AWS STS and accepts the call
    only if the role named in the answer is the hosting service's, the
    pattern HashiCorp Vault's AWS authentication uses ([Vault AWS
    auth][vault-aws], not reread for this answer). Those calls are the code exchange of HA-14, the
    limit, and the check of a hosted session that a Mac presents for a
    push grant. Cost: no secret to store or rotate; a few lines in each
    service. Risk: an STS outage stops those calls. Wrong if: the account
    service cannot reach STS from its network, when a secret in Secrets
    Manager, readable across the two accounts through a customer-managed
    KMS key ($1 a month), takes its place.

## Sources

Read on 1 December 2026. Lambda Web Functions, which AWS launched in
October 2026, are weighed in ADR 0029.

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
[ecr-price]: https://aws.amazon.com/ecr/pricing/
[kms-price]: https://aws.amazon.com/kms/pricing/
[psl]: https://github.com/publicsuffix/list/wiki/Guidelines
[aws-aup]: https://aws.amazon.com/aup/
[vault-aws]: https://developer.hashicorp.com/vault/docs/auth/aws
