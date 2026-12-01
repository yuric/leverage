# Hosted apps

Status: Proposed on 1 December 2026 in an office hours session with the
maintainer, for eng review. Nothing here is accepted into the
[main PRD](../PRD.md) yet. The `HA-` IDs refer to this proposal. It needs
the [admin page](../admin/PRD.md) first.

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

| ID | Requirement |
| --- | --- |
| HA-1 | FR-029 changes: every catalog entry still runs on the owner's Mac with no account or cloud service; a deployable entry also names its stack, static site or web app with PostgreSQL, and the optional outward action Deploy a live app, which the owner can waive. IM-23 changes the same way. |
| HA-2 | A deployable entry's prompt tells the agent to write the stack's manifest: the stack, the port, the health check path and, for the web app, that it needs a database. Leverage generates the Dockerfile for each stack from the manifest. A missing or invalid manifest fails the build with a plain reason. |
| HA-3 | The deploy builds only from a local folder. The Mac app resolves the task's work reference; for an Imaginarium task it is the app's per-task work folder. A reference that is not an existing local folder refuses the deploy with a plain reason. The server still never opens it. |
| HA-4 | At Submit, a content hash of the work folder is recorded on the task. (Eng review: builders submit through the API and MCP, not only the Mac app, so how the hash and an immutable snapshot are bound to Submit is open question 11.) |
| HA-5 | When the review passes, the task enters Finishing and Deploy a live app waits in a new action state, `awaiting_build`, instead of being requested at once. The helper builds the image through a new helper request kind, refuses if the folder's hash differs from the one recorded at Submit, and calls a new command, Record image digest (caller: the helper, acting as the app), which stores the digest and then runs `action.requested`. |
| HA-6 | If the build cannot start (the Mac app is closed, or Docker is not running), the task holds with a new reason, `build_unavailable`, and a Needs you item says what to start. The build retries when the app next runs. |
| HA-7 | Deploy a live app always goes to the owner (`owner_approval`). The approval shows and binds the image digest; the hosting service runs only that digest. |
| HA-8 | The helper, acting as the app, carries the action out, not the builder seat. It announces Start action (the helper becomes an allowed caller for this action) when the hosting service issues a push grant for that one image, valid for minutes, then pushes. The hosting service creates the function, database and route and runs the health check. |
| HA-9 | The hosting service returns a signed receipt naming the app's address and the digest it answers with. A new command, Record deploy receipt (caller: the helper), checks the signature and digest and reports the action done. A builder's report alone does not finish it. |
| HA-10 | The builder's fresh Finishing lease excludes Deploy a live app, and a task whose only open action is a deploy grants no builder lease. |
| HA-11 | A build failure, before Start action, lets the helper stop the action (`action_stopped`, the helper becomes an allowed caller of Stop action for it) with the usual choices, including Return for rework. A failure after Start action holds the task with a new reason, `deploy_failed`, and a Needs you item offers Try again and Waive. Try again is a new command, Retry deploy (caller: the owner), which closes the hold and deploys the same digest under the same approval. Waive tears down any partly created function, database and route. |
| HA-12 | Each app gets a database of its own on the shared cluster, created at its first deploy and kept across later deploys of the same app. Taking the app down deletes it. |
| HA-13 | One CloudFront distribution with a wildcard certificate serves `*.apps.ageoflever.com`. A router in the apps account picks the app by host from a name table, checks access, and forwards to the app's function or, for a static site, to its files in S3 (no function and no database). |
| HA-14 | A visitor without a valid gate cookie is sent to `accounts.ageoflever.com`, which, when the signed-in account owns the app or is an admin ([AD-7](../admin/PRD.md#requirements)), sends them back with a one-time code valid for seconds. The router exchanges the code with the account service, server to server, and sets a `__Host-` cookie for that one app host. An admin's open is recorded. With Share on, the router lets anyone in. `apps.ageoflever.com` is submitted to the Public Suffix List. |
| HA-15 | App responses are not cached at the edge, and the router reads the name table with at most a 60-second cache, so turning Share off takes effect within one minute. |
| HA-16 | The task page shows a Live app card in these states: building, waiting for approval (with the digest, Approve deploy, Waive and the apps it uses), putting it online, live and private (Open, Copy, a QR code, Share off, Remove app, apps used), shared (Copy link, Share on), no app left, failed before start (Return for rework, Waive), and failed after start (Try again, Waive). |
| HA-17 | An app that nobody uses costs no compute. If an app has not answered within 5 seconds, a page visit gets a "Waking up" page that retries on its own, and any other request gets 503 with Retry-After, never HTML. |
| HA-18 | The hosting service enforces the live apps limit from the admin page ([AD-16](../admin/PRD.md#requirements)), counting live apps and deploys in progress, and refuses a push grant over it. A failed deploy keeps its place until it is waived. A lowered limit leaves running apps alone and refuses new deploys until the account is under it. |
| HA-19 | The hosting service owns app records and figures. It offers the account service an admin API, called with a service credential, to list an account's apps, read an app's figures, make an app private and take it down, and it reads the live apps limit from the account service. Accounts are identified by the hosted account ID. |
| HA-20 | The hosting service records each app's views, visitors, wake-ups and server errors for the admin page. |
| HA-21 | 1,000 idle apps cost under $50 a month. That rules out a NAT gateway, RDS Proxy and a Secrets Manager secret per app; per-app database credentials go in the function's encrypted environment. |
| HA-22 | Apps are walled off from each other: an app cannot reach another app's function or network; it has no outbound internet; its code runs with no AWS permissions; and its database login reaches only its own database, with no grants on any other. |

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
   seconds (HA-12, HA-17).
4. A second deploy at the limit of 1 is refused by the hosting service
   (HA-18).
5. A folder changed after Submit and an image other than the approved
   digest are both refused, and the task is not Done without the receipt
   (HA-4 to HA-9).
6. A static-site entry deploys to S3 and opens at its address (HA-13).
7. 1,000 idle apps cost under $50 a month on the apps account's bill
   (HA-21).
8. With two apps of two accounts deployed, each app's code fails to reach
   the other app, the internet, any AWS API, and the other app's database
   (HA-22).

## Build order

1. A spike: one image built on the Mac running on Lambda with the Web
   Adapter in a sandbox account, with Aurora Serverless v2 at 0 capacity,
   timing five cold wakes. The bar is under 30 seconds in 5 of 5; otherwise
   the runtime is reconsidered.
2. An ADR for the hosting service, then the AWS Organization and the apps
   member account as CloudFormation under `infra/hosted-apps/`.
3. The manifest formats, the Dockerfiles and two deployable Imaginarium
   entries.
4. The hosting service: push grants, functions, databases, the router,
   the gate, Share, receipts and the admin API.
5. The server's new action state, hold reasons and commands.
6. The Mac side: hash at Submit, build and push, the Live app card.

## Open questions

1. **How the walls of HA-22 are built**: network placement of the app
   functions without a NAT gateway, and how each app's database login is
   created and limited.
2. **Database connections from Lambda** within the cost bar: a connection
   limit on each app's database login, or another Postgres-protocol option.
   The RDS Data API would change the stack and break parity with the Mac.
3. **The shared cluster wakes for everyone.** Any active app keeps it awake,
   about $44 a month while it is. Accept, or split it.
4. **Cookies before the Public Suffix List entry ships.** Until browsers
   carry it, an app can set cookies for `.apps.ageoflever.com` and
   `.ageoflever.com`, which can affect other apps' own cookies (not the
   gate's or the accounts cookie). Accept that at launch, or use a separate
   domain.
5. **Abuse.** Is an abuse report channel needed at launch?
6. **Names.** Who chooses `<name>`, how it stays unique, and which names are
   reserved.
7. **Analytics.** Whether views come from CloudFront logs or the router,
   and how long they are kept.
8. **The routing mechanism** (a CloudFront Function with a key-value store,
   or a router function) and its quotas.
9. **The receipt's signing key**: how the local API gets and rotates the
   hosting service's public key.
10. **Prices and wake time.** The costs above are estimates to check against
    AWS's price pages; AWS documents a database resume of up to 15 seconds,
    and others report 30 seconds or more.
11. **Binding Submit to the reviewed work.** Builders submit through the API
    and MCP, so the Mac app may not see Submit; an immutable snapshot of the
    folder should be bound to the accepted submission and built from.
12. **Lock and open apps.** Turning Share off still admits an owner's
    existing gate cookie; hosting needs an account-level disabled state,
    checked on access and on deploy.
13. **Deletion and teardown order.** Account deletion needs a durable
    teardown request that survives a hosting outage and fences late deploys.
14. **Updating an app at the limit.** The limit should reserve capacity by
    app, so an owner at 1 can deploy a new version, and a failed update must
    not tear down the live version's database.
15. **Service credential** between the account service and the hosting
    service across the two AWS accounts.
