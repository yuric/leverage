# Hosted apps

Status: Accepted 2026-12-01 by Claude as the owner's delegated judge, open
to override. Proposed on 1 December 2026 in an office hours session with
the maintainer; the owner put Hosted apps in this build the same day. The
acceptance covers the [proposed answers](#proposed-answers), the
requirement changes they make and
[ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md).
Answers marked "Decided by Claude for the owner, 2026-12-01, open to
override" were ruled on by the owner's delegated judge after an adversarial
review; the owner can still change them. The owner set the cost bar to $800 a
month on 2 December 2026 (HA-21). The requirements that change
the server, the helper, the Mac app, the account service and the marketing
page are in the [main PRD](../PRD.md#hosted-apps) as FR-170 to FR-188,
which name the `HA-` requirement each comes from; the hosting service's own
stay here as `HA-` IDs. It needs the [admin page](../admin/PRD.md) first.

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

Three decisions were changed after the session, as marked.

- **Scope.** Tasks from Imaginarium prompts that declare a deployable stack
  come first. Any task follows in a later version.
- **Access.** An app is private behind its owner's Leverage sign-in until
  the owner turns on Share, which makes a public link.
- **Limit and cost.** Every verified account, free or paid, may have the
  number of live apps that its plan's Hosted apps count sets in the Plan
  features grid on the admin Settings page (changed on 2 December 2026
  from one number set on the admin page for every account; that number's
  value is not carried into the grid, and an operator who wants another
  count sets it there, where each change is logged). The
  [defaults](../subscription/plan-features.md#defaults) are 1 for No
  subscription, Starter and Plus, and 10 for Pro. Apps sleep when nobody
  uses them.
- **Where it runs.** A new AWS Organization for Leverage. Every owner's
  apps run in one shared, new member account, not one per owner. The
  Organization is created in the account service's AWS account, which
  becomes its management account and runs no Hosted apps workload
  ([ADR 0030's amendment](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#amendment-2026-12-02-the-shared-account-is-the-management-account-owners-decision),
  the owner's decision of 2026-12-02). Apps live at `<name>.<apps
  domain>`, which is `<name>.ageoflever.com` for now (the owner's decision of
  2026-12-03, setting aside a domain bought for apps alone; answer 4).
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
| HA-5 | When the review passes, the task enters Finishing and Deploy a live app waits in a new action state, `awaiting_build`, instead of being requested at once. The helper builds the image from the snapshot through a new helper request kind, refuses if the snapshot's hash differs from the one recorded at Submit, and calls a new command, Record image digest (caller: the helper, acting as the app), which stores the digest and then runs `action.requested`. The snapshot and the image leave out `.git/`, `.env` and `.env.*`, `node_modules/` and `.DS_Store`. |
| HA-6 | If the build cannot start (the Mac app is closed, Docker is unavailable, or the Mac build's bundled image tools are unavailable), the task holds with a new reason, `build_unavailable`, and a Needs you item says what to start or reinstall and offers Waive, which waives Deploy a live app. The build retries when the app next runs. (Question 11 adds Waive.) |
| HA-7 | Deploy a live app always goes to the owner (`owner_approval`). The approval shows and binds the image digest; the hosting service runs only that digest. |
| HA-8 | The helper, acting as the app, carries the action out, not the builder seat. It announces Start action (the helper becomes an allowed caller for this action) when the hosting service issues a push grant for that one image, valid for minutes, then pushes. The hosting service creates the function, database and route and runs the health check. |
| HA-9 | The hosting service returns a signed receipt naming the app's address, the digest it answers with, and the action, task and workspace it was deployed for. A new command, Record deploy receipt (caller: the helper), checks the signature against the hosting service's public keys shipped in the contract, and checks the digest, action, task and workspace against its own, and reports the action done. A builder's report alone does not finish it. (Question 9.) |
| HA-10 | The builder's fresh Finishing lease excludes Deploy a live app, and a task whose only open action is a deploy grants no builder lease. |
| HA-11 | A build failure, before Start action, lets the helper stop the action (`action_stopped`, the helper becomes an allowed caller of Stop action for it) with the usual choices, including Return for rework. A failure after Start action holds the task with a new reason, `deploy_failed`, and a Needs you item normally offers Try again and Waive. Try again is a new command, Retry deploy (caller: the owner), which closes the hold and deploys the same digest under the same approval. Waive tears down only what that deploy created: an earlier version of the same app that is live stays, with its database. (Question 14 adds the last sentence's limit.) On an app that has been live, a Waive never drops the database or the login, whoever made them, and on an app that two deploys have been live on it never removes the whole app; those go only with the removal of the app, so a login or database a failed deploy made there stays until then. The exception is a Waive of the only deploy the app was live through, which takes the whole app ([ADR 0035](../adr/0035-one-fenced-lease-per-app-database.md), item 5; proposed by the orchestrator under the owner's delegation, 2026-12-07). If the approved image is missing or damaged, the owner can return the same task for rework before or after Start. The live app and database stay. Replacement files require another review, build and owner approval (FR-180). Until the replacement starts, a later Waive or Cancel targets only the interrupted grant. Contract edits keep other actions that already started or finished. At the passing review, the owner decides each outstanding started action through Unconfirmed action. A previously started action later stopped keeps its own owner decision before rework. |
| HA-12 | Each app gets a database and a database login of its own on the shared cluster, created at its first deploy and kept across later deploys of the same app. The login owns only its database, is the only role allowed to connect to it, has a connection limit, and has its idle sessions closed after 60 seconds. A database over 1 GB is closed: its login's connection limit goes to 0 and the login's sessions are ended, and the Live app card says the database is full. Making the database read-only and revoking the login's privileges on it are tried as well, best effort: the login owns its database and can undo both with `SET` or as the owner, so they are not counted on. Taking the app down deletes both. (Questions 1, 2 and 10. The closing and its best-effort steps were decided by Claude as the owner's delegated judge, 2026-12-02, open to override.) |
| HA-13 | One CloudFront distribution with a wildcard certificate serves `*.<apps domain>`. A router function in the apps account, outside the apps' network, picks the app by host from a name table, checks access, and invokes the app's function or, for a static site, answers with its files from S3 (no function and no database). A static site with a file over 4 MB is refused at deploy. A shared static site is served by CloudFront from S3 through its cache, chosen per app by a viewer function from an edge copy of the name table; every other request goes to the router, which never lets CloudFront keep an answer. A WAF rate rule limits each address. At the $800 bar the hosting service refuses new apps and new deploys, a redeploy of a live app among them, and live apps keep serving, so spend can pass the bar (the owner's decision of 2026-12-03, "Stop new apps only"); the [operator guide](../../infra/hosted-apps/README.md#budget-stop) says how, and what to do by hand when spend passes $800. The router answers every request within 30 seconds; CloudFront's origin response timeout is 45 seconds and an app's function timeout is 60 seconds. (Questions 4 and 8. The cache, the WAF and the budget stop were decided by Claude as the owner's delegated judge, 2026-12-02, open to override.) |
| HA-14 | A visitor without a valid gate cookie is sent to `accounts.ageoflever.com`, which, when the signed-in account owns the app or is an admin ([AD-7](../admin/PRD.md#requirements)), sends them back with a one-time code valid for seconds to the reserved path `/.leverage/gate` of the app's host. The router answers that path itself, never the app, exchanges the code with the account service, server to server, and sets a `__Host-` cookie for that one app host. The router removes the gate cookie from every request before the app sees it, and drops any `Set-Cookie` for the gate cookie's name from the app's answers. An admin's open is recorded. With Share on, the router lets anyone in. For now the apps domain is `ageoflever.com` and is not submitted to the Public Suffix List. (Questions 4 and 12.) |
| HA-15 | App responses are not cached at the edge, except a shared static site's files (HA-13), which leave the edge when the viewer function's copy of the name table drops the app at Share off, Make private or Lock (the copy's propagation is for the spike to measure; a browser may keep a file a minute more), and the router reads the name table, which also carries the owning account's state (HA-23), with at most a 60-second cache, so turning Share off or locking the account takes effect within one minute. (Question 12 adds the account's state. The static site exception was decided by Claude as the owner's delegated judge, 2026-12-02, open to override.) |
| HA-16 | The task page shows a Live app card in these states: building, waiting for approval (with the digest, Approve deploy, Stop and the apps it uses), putting it online, live and private (Open, Copy, a QR code, Share off, Remove app, apps used), shared (Copy link, Share on), no app left, failed before start (Return for rework, Waive), and failed after start (Try again, Waive, and Remove app when the receipt failed its check). A missing or damaged approved image offers Return for rework. A Share or Remove app change shows as being made until the helper reports it. A Share change that ends with no confirmed result shows as not confirmed, with Make private (FR-187). A live app's card also offers Rename (HA-28, FR-205) (proposed by the orchestrator under the owner's delegation, 2026-12-05). |
| HA-17 | An app that nobody uses costs no compute. If an app has not answered a GET or HEAD request within 5 seconds, a page visit gets a "Waking up" page that retries on its own, and any other GET or HEAD gets 503 with Retry-After, never HTML. A request with any other method waits up to 30 seconds and then gets 503 with Retry-After, so that a slow write is not reported failed while it may still finish. (Question 10 adds the other methods.) The 5 seconds are counted by the router; the visitor sees the page later, after the router's cold start, CloudFront and TLS (proposed by the orchestrator under the owner's delegation, 2026-12-07). |
| HA-18 | The hosting service enforces the live apps limit from the admin page ([AD-16](../admin/PRD.md#requirements)) by app, not by deploy: an app holds a place from its first push grant until it is taken down or its failed first deploy is waived, and a later deploy from the same task updates that app without another place. The hosting service refuses a push grant for a new app over the limit. A lowered limit leaves running apps alone and refuses new apps until the account is under it. (Question 14.) The hosting service counts a place for each web app from its first push grant until it is taken down, or until its first grant is found never to have completed, against the places the apps account's Lambda quota leaves, and refuses a push grant for a new web app with `web_app_places_full` when none is left. |
| HA-19 | The hosting service owns app records and figures. It offers the account service an admin API to list an account's apps, read an app's figures, make an app private, take it down, set an account's state (HA-23) and tear an account down (HA-24), and it reads the live apps limit from the account service. Accounts are identified by the hosted account ID. Both directions authenticate with the calling service's AWS role, with no shared secret: the account service's web task role reads and makes the admin's changes, and its worker role delivers account states and teardowns. (Questions 12, 13 and 15.) |
| HA-20 | The router writes one line per request, with no IP address in it, and the hosting service folds the lines each hour into each app's figures for the admin page as [AD-7](../admin/PRD.md#requirements) lists them. Visitors are counted with a key that changes weekly. A database's size is read only while the cluster is already awake. The lines are kept 14 days; the daily figures are kept until the app is taken down. (Question 7.) |
| HA-21 | The apps account's cost bar is $800 a month, set by the owner on 2 December 2026: the monthly budget (`MonthlyBudget`) at which new apps and new deploys are refused. Spend alerts go to several recipients by email and SMS at $100, then every $40 through $780, then at $800, 19 in all, and none beyond $800 (the owner's decision of 2026-12-03). It is not a ceiling on spend: live apps keep serving and billing past it with no product ceiling, and AWS Budgets reads spend hours late. Idle apps still cost close to nothing: [answer 10](#proposed-answers) prices 1,000 idle apps at about $20 and a month with 10 of them in use at about $55 to $65. That rules out a NAT gateway, VPC interface endpoints, RDS Proxy and a Secrets Manager secret per app; per-app database credentials go in the function's encrypted environment. (Questions 1 and 10.) |
| HA-22 | Apps are walled off from each other: an app cannot reach another app's function or network; it has no outbound internet; its code runs with no AWS permissions; and its database login reaches only its own database, with no grants on any other. |
| HA-23 | The hosting service keeps a state for each account: active, disabled or being torn down. The account service sets it to disabled when the account is locked ([AD-12](../admin/PRD.md#requirements)) and back to active on Unlock. The router refuses every request to a disabled account's apps, whatever cookie it carries, and the hosting service refuses push grants and deploys for it. (Question 12.) |
| HA-24 | Deleting a hosted account writes a teardown request in the account service's database in the same transaction, and the account service's worker sends it to the hosting service until the hosting service confirms it. The hosting service first marks the account as being torn down, which refuses new grants and stops any deploy in progress at its next step, then removes each app's route, function, database, image and files. (Question 13.) |
| HA-25 | Only the hosting service can make or change an app's function, and only inside the apps' network: an organization policy refuses making or changing an app function outside the apps' VPC, subnets and security group, refuses a function URL on any function but the hosting service's own, refuses granting another principal the right to invoke an app, and lets the hosting service pass only the app execution role. (Question 1.) |
| HA-26 | Every app has an address `<name>.ageoflever.com` whose name Leverage chooses: the catalog entry's short name and four random lowercase letters and digits, or more after a name drawn was found taken (HA-30). A name is never given to another app, even after its app is taken down. No app is ever given a reserved name: `accounts`, `www`, `admin`, `api`, `mail`, `app`, `apps`, `help`, `status` and `login`, which include the service's own hosts. The owner and an admin can rename a live app (HA-28): the name it leaves is retired, never answered and never given to any app again. (Question 6; decided by Claude for the owner, 2026-12-01, open to override. Renaming (proposed by the orchestrator under the owner's delegation, 2026-12-05).) |
| HA-28 | The owner can rename a live app from its Live app card, and an admin from the app's admin page. The person types a prefix, 1 to 42 lowercase letters, digits and single hyphens, starting and ending with a letter or digit and holding no blocked word: read in lower case, with `i` and `l` read as one letter (in the blocked words too), the hyphens dropped, each digit read as the letter it resembles (`0`, `1`, `3`, `4`, `5`, `7` and `8` as `o`, `l`, `e`, `a`, `s`, `t` and `b`) or dropped, each one either way whatever the others are read as, so that a name is refused when any such reading of it is, the other digits dropped, and `rn` and `vv` read as `m` and `w` or as written, it may not contain `leverage` or `ageoflever` anywhere; each part between its hyphens, read the same way, may not be `login`, `signin`, `verify`, `account`, `secure`, `wallet` or `bank`, so `bankside-cafe` and `blog-index` pass and a word split by a hyphen, such as `sign-in`, passes too; and no part may start with `paypal`, `apple`, `google`, `microsoft`, `amazon` or `stripe`, so `apple-pie-recipes` is refused, unless an admin renaming the app allows a brand; the new name is that prefix, a hyphen and four random lowercase letters and digits that Leverage chooses, so it is never a reserved name. A new app's catalog short name is held to the same rule, and the characters Leverage adds to a new or renamed app's name (four, or up to eleven for a new app, HA-30) never make the whole name refused. The hosting service writes the new name only if no app ever had it, retires the old one and changes the app in one transaction. A retired name is never given to any app again, and its address answers as an address with no app, with no redirect: at once from the hosting service, and for a shared static site at the edge within about a minute, or by the next hourly mend if withdrawing it there fails; the gate never resolves it, and only the admin page's search finds it. Share, an admin's Make private, the account's state and the figures carry over; gate cookies, which belong to one address, do not. The app keeps its earlier names, and is renamed at most 20 times. A rename is refused while a deploy of the app runs and while its account is locked or being deleted, and the owner's while an admin's Make private holds for the app or its account. No change to an app's name entry made around a rename, by Share, Make private, Allow share, Lock, Unlock or an account's teardown, lands on a retired name. Renaming stays off until the owner turns it on. (proposed by the orchestrator under the owner's delegation, 2026-12-05; the blocked words approved by the managing orchestrator, 2026-12-05, for renames only; the rule for a new app's short name and the readings proposed by the orchestrator under the owner's delegation, 2026-12-07; waiting for the owner (question 74); sign-in words as whole parts, brands at the start of a part and the admin's brand override proposed by the orchestrator under the owner's delegation, 2026-12-07; waiting for the owner (question 79); each digit read as its letter or dropped proposed by the orchestrator under the owner's delegation, 2026-12-07; waiting for the owner (question 80)) |
| HA-27 | An abuse address is published on the marketing site, in the terms, and on the "Waking up" and gate pages. An admin who reads a report uses Make private or Take down ([AD-7](../admin/PRD.md#requirements)). (Question 5; decided by Claude for the owner, 2026-12-01, open to override.) |
| HA-29 | The hosting service deletes the images an app's repository holds that nothing may still bring live. It never deletes the live image, an image a Waive or a pending repair could put back, or the newest grant's while it may still go live. An app left reserved by a repair that withdrew its route keeps the images that repair could have put back until its next deploy goes live, also when the repair ended with nothing to put back. Every hour it reads each live or reserved app's repository and hands the other images to a worker that deletes them, at most 500 for an app each hour: a failed deploy's image, and an approved image whose grant expired or was superseded before its deploy started, among them. A deploy refuses an image over 1 GiB by its compressed size in the registry, or whose size the registry does not report, with `image_invalid`, before anything is made; the cap applies to the image a deploy runs. The hourly figures record each repository's total size, and an operator alarm fires when the sum over the live and reserved apps stays over 300 GB for two hours. The push grant's registry token lasts 12 hours. The 1 GiB cap, about thirteen times the measured to-do app's image and inside Lambda's 10 GB limit on an unpacked image, and the 300 GB threshold, twice answer 10's 1,000 apps of about 150 MB each, are the delegated choices. (proposed by the orchestrator under the owner's delegation, 2026-12-07) |
| HA-30 | A new app's name is chosen within bounds. It starts with a short name from the hosting service's list of catalog short names, or with `app` when the grant's short name is not on that list or the grant has no catalog entry; the server sends `app` for a catalog id that is not in the task's published catalog revision. Each account makes at most 50 new app names a UTC day: a push grant that would make another is refused `403 name_limit_reached`, with no app made and no name or place taken, and a grant for an app that exists is not refused. A drawn name that is already taken is drawn again with one more random character, never past the 63 characters of a DNS label, so the suffix is 4 to 11 characters; after 8 draws the grant is refused `503 unavailable` and makes nothing. A rename keeps four characters and is not counted toward the day's limit. (proposed by the orchestrator under the owner's delegation, 2026-12-07) The limit of 50 a day, far above what one owner builds from the gallery in a day, is the delegated choice, waiting for the owner (question 78). |

### Settled during the build

Decided by the orchestrator on 2026-12-01 while the server and the Mac
side were built.

- **The manifest (HA-2).** The manifest is `leverage-app.json` at the
  root of the work folder.
- **Web apps are npm apps (HA-2).** A web app is an npm app: the image
  runs `npm start`, which listens on the port in `PORT`, and runs
  `npm run migrate` on the hosting service's migrate event when the app
  defines that script, answering `{"leverage": "migrate", "status": 200}`
  only when it succeeds.
- **The image digest (HA-5, HA-7).** The digest is the
  `containerimage.digest` that `docker buildx` reports. It is recorded
  with Record image digest before the approval, and the helper checks it
  again at push, so that only the approved image goes online.
- **The hosted session's Keychain item (FR-188).** The item limits access
  through its trusted-application list, which names only the Leverage app.
  The app gives the session to the helper it launches over the helper's
  standard input; a helper started any other way has none. A public build
  has the hosting origin compiled in. macOS then asks the owner before
  another program reads the item, rather than refusing outright. A hard block needs signing entitlements
  (a keychain access group), which is a known limitation of version 1.

## Live app card states

Decided in the design review on 1 December 2026, for HA-16.

| State | What the owner sees |
| --- | --- |
| Building and deploying | A checklist of four steps: Build on this Mac, Upload to Leverage, Start the database, Check it answers. The current step is named, such as "Uploading to Leverage…", and from 30 seconds on the elapsed time shows, such as "1 min 20 s". |
| Build not possible | "Open Docker to build this app." with Try again |
| Approved image unavailable | The card says the approved build is missing or damaged on this Mac and offers Return for rework. |
| Failed at a step | The step and the reason in plain words, such as "Couldn't put it online: the app didn't answer its health check within 2 minutes.", with the choices HA-11 allows |

## Done when

1. "Pocket to-do", sent from the Imaginarium, reaches Done with a private
   address that its owner opens on a phone (HA-1 to HA-9).
2. While private, another signed-in account and a signed-out visitor
   cannot open it; with Share on, a signed-out visitor can, and within a
   minute of turning Share off, cannot (HA-14, HA-15).
   (Proven on stand-ins only; the AWS run is still open:
   `hosting/test/deploy_to_router_flow_test.rb`
   `test_a_deployed_web_app_is_gated_shared_and_gated_again` deploys an app
   through the real Deployer and checks the router on the suite's fakes: a
   signed-out visit goes to the gate, another account's code sets no cookie,
   the owner opens it, with Share on a signed-out visitor does, and 61 seconds
   after Share off the visitor is gated again. The edge's cache and
   propagation, and a real signed-out visit, stay open.)
3. A saved to-do is still there after the app and its database have slept
   and woken; the first visit shows "Waking up" and the wake takes under 30
   seconds, including once after the database has slept more than 24 hours
   (HA-12, HA-17).
4. A second app at the limit of 1 is refused by the hosting service, and a
   second deploy of the same app is not (HA-18).
   (Proven on stand-ins only; the AWS run is still open:
   `hosting/test/control_api_test.rb`
   `test_limit_one_refuses_a_second_app_but_not_a_second_deploy_of_the_same_app`.)
5. A folder changed after Submit and an image other than the approved
   digest are both refused, and the task is not Done without the receipt
   (HA-4 to HA-9).
   (Proven on stand-ins only; the AWS run is still open:
   `mac/Tests/LeverageHelperTests/HostedAppsTests.swift` "a snapshot changed
   after Submit is never built: the action stops with snapshot_changed";
   `mac/Tests/LeverageHelperTests/HostedAppsHardeningTests.swift` "a registry
   that reports another digest than the approved one is caught: nothing is
   deployed"; `hosting/test/deployer_test.rb`
   `test_a_deploy_that_does_not_match_its_grant_is_refused_before_any_step`;
   `api/test/engine/hosted_apps_test.rb` "the owner cannot mark a deploy done,
   and a builder cannot start it (FR-179)" and "an invalid receipt holds the
   task; after a retry the earlier grant's receipt is stale; the new one
   finishes".)
6. A static-site entry deploys to S3 and opens at its address (HA-13).
   (Proven on stand-ins only; the AWS run is still open:
   `hosting/test/deploy_to_router_flow_test.rb`
   `test_a_deployed_static_site_opens_at_its_host` deploys a site's files to
   the fake sites bucket and opens them at its host, gated while private and
   for anyone once shared. The real edge (checklist item 15) stays open.)
7. The priced model in [answer 10](#proposed-answers), with its inputs
   replaced by the measured sample that answer describes, gives the cost
   of 1,000 idle apps and of a month with 10 apps in use, both under the
   $800 bar (HA-21).
8. With two apps of two accounts deployed, each app's code fails to reach
   the other app, the internet, any AWS API, and the other app's database,
   and the credentials an app can read do nothing useful outside it
   (HA-22).
9. Within a minute of locking an account, its owner's existing gate cookie
   no longer opens its app; an account deleted while the hosting service
   cannot be reached has no app, database or image left once it can
   (HA-23, HA-24).
   (Proven on stand-ins only; the AWS run is still open:
   `hosting/test/deploy_to_router_flow_test.rb`
   `test_lock_make_private_and_take_down_of_a_deployed_web_app` shows a Lock
   refusing the owner's old cookie for good, and
   `test_an_account_teardown_leaves_nothing_serving_running_or_held` shows no
   function, database, image, site file or edge entry left after teardown and
   nothing new able to begin. The account, app, name, grant, deploy and
   closed repository-use records are kept by design, retired, not deleted.
   An account deleted while the hosting service cannot be reached, and a lock
   and teardown after a real outage, stay open.)
10. Each guard of HA-25 refuses an attempt to break it.

None of the ten has a recorded pass on AWS with the hosting service. It
is deployed, and the test apps of its verification deployment ran on it
on 5 December 2026
([results](../../infra/hosted-apps/README.md#results-of-5-december-2026)).
Item 2 relies on the edge's cache behaviour
and propagation (checklist item 15) and on the signed-out visit and the
second account's attempt, which only a deployed service can show; item 6
on the same edge (item 15); item 3 on a measured wake after 24 hours and
on the cluster pausing with the database guard running; item 7 on the
measured sample of answer 10; and item 9 on a lock and a teardown after an
outage run end to end. The WAF rule (checklist item 16) belongs to the
cost gate, not to item 2 or 6. A box ticked in the spike's checklist does
not meet one of these on its own.

## Build order

1. The spike in [The spike](#the-spike). The bar is a wake under 30
   seconds in 5 of 5 cold wakes and in the wake after more than 24 hours,
   and every wall and guard holding; otherwise the runtime is reconsidered.
2. [ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md)
   for the hosting service, then the AWS Organization in the shared
   account, which becomes its management account, the apps member account and its organization policies as
   CloudFormation under `infra/hosted-apps/`, with the Lambda concurrency
   quota raised for the apps' reserved concurrency (question 2), and the
   hosted zone and wildcard certificate for the apps domain,
   `ageoflever.com` for now, made.
3. The manifest formats, the Dockerfiles and two deployable Imaginarium
   entries.
4. The hosting service: push grants, functions, databases, the router,
   the gate, Share, receipts, account states, teardown and the admin API.
5. The server's new action state, hold reasons and commands, as listed in
   [Changes to the main PRD at acceptance](#changes-to-the-main-prd-at-acceptance).
6. The Mac side: the snapshot at Submit, build and push, the Live app card.
7. The account service: the calls of HA-19, the teardown request of HA-24,
   the hosted session checks the hosting service asks for, and the ADR
   that amends ADR 0028's role scopes (answer 13).

## The spike

The spike answers what reading cannot: wake times, and whether the walls,
the guards and the database setup work as answered below. The maintainer
runs it in the apps member account in us-east-1, where the organization
policies already bind, as the owner decided on 2026-12-03 ("run the Hosted
apps spike in the apps member account"); never in the account service's
account. The operator signs in as a new IAM user of the apps account.
Nothing in it is kept.

Resources:

- A VPC with two private subnets in two Availability Zones, no internet
  gateway, no NAT gateway and no VPC endpoints. Security group `apps` allows
  outbound TCP 5432 to security group `db` only; `db` allows inbound TCP
  5432 from `apps` only. A Route 53 Resolver DNS Firewall rule group allows
  only the cluster's endpoint names and blocks every other name.
- An Aurora PostgreSQL cluster, version 17.4 or later (auto-pause needs
  16.3 or later, the Data API 17.4 or later in this version line), with one
  `db.serverless` writer, minimum 0 ACU, maximum 2 ACU (the database
  stack's `MaxCapacity`, default 2, allowed 1 to 2), 300 seconds until
  auto-pause, the Data API on, no IAM roles, `rds.allowed_extensions` set
  as in answer 1, and its administrator password in Secrets Manager.
- Two databases and logins made through the Data API as in
  [answer 1](#proposed-answers), `app_a` and `app_b`.
- Two ECR repositories, one per app as in ADR 0030, and the image of a small
  to-do web app with PostgreSQL, built on a Mac for `linux/arm64` with the
  Lambda Web Adapter, made as HA-2 says, pushed with a 15-minute role session
  scoped to its repository and the ECR token made from it, which AWS
  documents as valid for 12 hours ([ADR 0030](../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md),
  correction of 2026-12-07).
- Two Lambda functions from that image, `app-a` and `app-b`, arm64, 512 MB,
  60-second timeout, reserved concurrency 2, in the two subnets with
  security group `apps`, sharing the app execution role of answer 1, each
  with its own database's login.
- A router function, not in the VPC, with a function URL that checks a
  secret header, behind a CloudFront distribution on its default
  `cloudfront.net` name with a 45-second origin response timeout.
- The organization policy of HA-25, which binds the apps account, and a
  role standing in for the hosting service.

Measurements:

1. Five cold wakes: with the cluster paused (`ServerlessDatabaseCapacity`
   at 0) and no warm function, time a page visit from the request to the
   first byte of the app's answer, and note when "Waking up" showed.
2. One wake after the cluster has been paused more than 24 hours, the
   "deeper sleep" AWS describes ([Aurora auto-pause][aurora-pause]).
3. That the cluster pauses within 15 minutes of the last request while
   the functions' environments are still warm, which tests the 60-second
   idle session timeout of answer 2. The bound was 10 minutes until the
   pause of about 13 minutes measured on the deployed service was
   accepted (proposed by the orchestrator under the owner's delegation,
   2026-12-07).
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
14. As the administrator, a member of `rds_superuser`, on a database its
    login owns: setting the login's connection limit to 0, ending its
    sessions, setting `default_transaction_read_only` on the database,
    revoking and granting back `CONNECT, CREATE, TEMPORARY`, and setting
    the timeouts on the login; and which of these the login can undo
    (HA-12).
15. The edge of HA-13: a shared static site served from the bucket through
    the cache, a private site and a web app never answered from it, even
    for simultaneous requests, and how long a change of the edge's copy of
    the name table takes to apply.
16. The WAF rate rule, and the budget stop invoked by hand: new apps and
    deploys refused, live apps still serving, then the stop removed.

Measurements 14 to 16 were added by Claude as the owner's delegated judge,
2026-12-02, open to override. The operator checklist in
[infra/hosted-apps/README.md](../../infra/hosted-apps/README.md#the-spike-as-an-operator-checklist)
numbers them 14 to 17.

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

Each question keeps its text. Where the answer is a design choice, the
choice and its reasons, costs, risks and sources live in
[ADR 0030][adr] and the answer links to it; answers 5, 6, 10 and 11, which
are about the product, the cost bar and the task flow, are given here in
full.

1. **How the walls of HA-22 are built**: network placement of the app
   functions without a NAT gateway, and how each app's database login is
   created and limited.

   **Answer.** A sealed network, an execution role that denies function
   code every action, the organization-policy guards of HA-25, and
   per-app logins made and hardened through the Data API: [ADR 0030,
   Network and permissions][adr-net] and [Database][adr-db]. What the owner
   notices: apps write no logs in version 1. Wrong if: an app ever needs to
   call a service outside AWS or an AWS API, which version 1 excludes.

2. **Database connections from Lambda** within the cost bar: a connection
   limit on each app's database login, or another Postgres-protocol option.
   The RDS Data API would change the stack and break parity with the Mac.

   **Answer.** Plain Postgres, bounded by reserved concurrency of 2, one
   lazy connection per environment, a connection limit of 5 per login and a
   60-second idle session timeout; no RDS Proxy: [ADR 0030,
   Database][adr-db]. The apps account's concurrency quota is raised before
   launch (build order step 2). Wrong if: shared apps draw real traffic,
   when the reservation per app becomes a setting.

3. **The shared cluster wakes for everyone.** Any active app keeps it awake,
   about $44 a month while it is. Accept, or split it.

   **Answer.** Accept one cluster, capped by `MaxCapacity`, which
   defaults to 2 ACU and allows 1 to 2: [ADR 0030, Database][adr-db]. The figure of about $44 holds; answer 10 prices the
   month in which apps are used. Wrong if: one app keeps the cluster busy
   for days, when it moves to a cluster of its own.

4. **Cookies before the Public Suffix List entry ships.** Until browsers
   carry it, an app can set cookies for `.apps.ageoflever.com` and
   `.ageoflever.com`, which can affect other apps' own cookies (not the
   gate's or the accounts cookie). Accept that at launch, or use a separate
   domain.

   **Answer.** Decided by the owner, 2026-12-03: "lets use ageoflever.com
   for now `<appname>.ageoflever.com`". For now, apps live at
   `<name>.ageoflever.com`, with no separate domain and no Public Suffix
   List entry. This sets aside Claude's ruling of 2026-12-01, which chose a
   domain bought for apps alone; buying one is deferred, not ruled out. The
   cookie and safe-browsing risks are accepted for launch, with no Public
   Suffix List entry (the owner, 2026-12-03; question 39 of
   [the implementation record](../IMPLEMENTATION.md#questions-for-the-owner)):
   see [ADR 0030's amendments of 2026-12-03][adr-domain-amend] and the four
   reasons in [ADR 0030, Domain][adr-domain]. HA-13, HA-14 and the decision
   "Where it runs" name it.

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
   offensive names and a first-come rule. The owner, 2026-12-03: "Forget
   about renaming for now." Renaming, by the user and in the admin page, is
   deferred and wanted as backlog. The reserved names stay the service's own
   hosts, which now share `ageoflever.com` with the apps; a chosen name
   always carries a suffix, so it cannot equal one (HA-26).
   Renaming was taken up again on 2026-12-05 under the owner's
   delegation: the person renaming types the prefix and Leverage keeps
   adding the suffix, so no reserved list or first-come rule is needed,
   and a short list of blocked words, Leverage's own and the commonest of
   sign-in pages and the brands they imitate, read through lookalike
   digits, is refused in a rename's prefix (HA-28, proposed by the
   orchestrator under the owner's delegation, 2026-12-05; renames only,
   by the managing orchestrator, 2026-12-05). A new app's catalog short
   name follows the same rule (proposed by the orchestrator under the
   owner's delegation, 2026-12-07; waiting for the owner (question 74)).
   Leverage's own names are refused anywhere, a sign-in word only as a
   whole part between hyphens, and a brand at the start of a part, which
   an admin's rename may allow (proposed by the orchestrator under the
   owner's delegation, 2026-12-07; waiting for the owner (question 79)).
   A full brand check is the owner's decision. Renaming stays off until
   the owner is back and turns it on.

7. **Analytics.** Whether views come from CloudFront logs or the router,
   and how long they are kept.

   **Answer.** From the router, folded hourly; visitors counted with a
   weekly salt; database size read only while the cluster is already awake:
   [ADR 0030, Figures][adr-figures]. Lines are kept 14 days and the figures
   until the app is taken down (HA-20). Wrong if: the admin page needs live
   figures, which an hourly fold cannot give.

8. **The routing mechanism** (a CloudFront Function with a key-value store,
   or a router function) and its quotas.

   **Answer.** A router function behind one CloudFront distribution, with
   the name table in DynamoDB; requests capped at 60 seconds, the router
   answering within 30 and CloudFront's origin response timeout at 45
   (decided by Claude for the owner, 2026-12-01, open to override): [ADR
   0030, Routing and the gate][adr-routing]. Wrong if: apps need answers
   over 6 MB, when the router streams them.

9. **The receipt's signing key**: how the local API gets and rotates the
   hosting service's public key.

   **Answer.** A P-256 key in KMS, with the current and next public keys
   shipped in the contract, receipts bound to the action, task and
   workspace, and the threat model of misused Sign permission and a
   disabled key: [ADR 0030, Receipts][adr-receipts]. Wrong if: the time until
   owners install a release without a retired key is unacceptable, when the
   keys are fetched from the account service, a second outside call for the
   local API.

10. **Prices and wake time.** The costs above are estimates to check against
    AWS's price pages; AWS documents a database resume of up to 15 seconds,
    and others report 30 seconds or more.

    **Answer.** The idle bar holds; the month with apps in use does not
    stay under $50, and that bar is the owner's to confirm. The wake times,
    the daily wake if the spike needs it, the weekly warm invokes and the
    limits per login are in [ADR 0030, Waking and warm invokes][adr-wake]
    and [Database][adr-db]; the spike measures the wake after more than 24
    hours (Done when 3).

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
    costs about $55 to $65, under the $800 bar the owner set on 2 December
    2026 (HA-21).

    Done when 7 is measured in two parts. The model above, per item, is
    checked against a measured sample: 20 idle apps deployed for 7 days
    with cost allocation tags, their per-app costs read from Cost Explorer
    and scaled to 1,000, with the fixed items added; and 7 days of 10 apps
    given scripted visits 12 hours a day, from which the cluster's awake
    hours and average ACU replace the model's guesses.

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

    **Answer.** Yes, HA-23: the account's state is in every name table
    entry, checked on each request and each deploy step, and the gate
    cookie's generation ends existing cookies on Make private and Lock:
    [ADR 0030, Routing and the gate][adr-routing]. Lock and Unlock reach the
    hosting service through the account service's worker (answer 13). Wrong
    if: other account states, such as an unpaid plan, must close apps.

13. **Deletion and teardown order.** Account deletion needs a durable
    teardown request that survives a hosting outage and fences late deploys.

    **Answer.** HA-24: a teardown request written in the deletion's
    transaction and delivered by the account service's worker until
    confirmed; the account marked first, then routes removed before anything
    else: [ADR 0030, Between services][adr-between], which also names the two
    roles of ADR 0028 whose scopes change. Wrong if: deletion must be
    confirmed to the owner only after the apps are gone, which today it is
    not.

14. **Updating an app at the limit.** The limit should reserve capacity by
    app, so an owner at 1 can deploy a new version, and a failed update must
    not tear down the live version's database.

    **Answer.** Yes, HA-18 and HA-11. An app belongs to the task that first
    deployed it, and a later deploy of the same task, after Return for
    rework or Retry deploy, updates it without another place; a different
    task makes a new app and needs one. A failed update leaves the live
    version and its database in place; how versions and images sit side by
    side is in [ADR 0030, Pushing and images][adr-push]. Risk: a migration
    that the new version ran before failing stays applied; the deployable
    prompts ask for migrations that only add. Wrong if: an owner needs to
    update an app from a new task, which is not in version 1.

15. **Service credential** between the account service and the hosting
    service across the two AWS accounts.

    **Answer.** AWS roles both ways, no shared secret: an IAM-authenticated
    admin API for two named roles of the account service, and a signed
    `sts:GetCallerIdentity` request with an audience header, checked only at
    the pinned STS endpoint: [ADR 0030, Between services][adr-between].
    Wrong if: the account service cannot reach STS, when a secret in Secrets
    Manager, readable across the two accounts through a customer-managed KMS
    key, takes its place.

## Changes to the main PRD at acceptance

These changed in the [main PRD](../PRD.md) and the contract when the
proposal was accepted; the server code that needs them follows in the same
pull request:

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
  build that cannot start, and Try again and Waive for a failed deploy.
  An unavailable approved image offers Return for rework instead.
- **Helper request kinds.** The snapshot and the build (HA-4, HA-5).
- **Reviewer access.** The review's work reference is the snapshot's path,
  readable by seats on the owner's Mac only, as the work folder is today
  (answer 11).
- **Terms.** Live app, apps domain, snapshot and receipt, if the Terms table
  takes them.
- **The admin page.** AD-4's Apps column and AD-7's app page read from the
  hosting service's admin API (HA-19).

## Sources

Read on 1 December 2026. The ADR holds the sources of the design.

[adr]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md
[adr-net]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#network-and-permissions
[adr-db]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#database
[adr-domain]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#domain
[adr-domain-amend]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#amendment-2026-12-03-apps-live-under-ageoflevercom-owners-decision
[adr-figures]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#figures
[adr-routing]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#routing-and-the-gate
[adr-receipts]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#receipts
[adr-wake]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#waking-and-warm-invokes
[adr-between]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#between-services
[adr-push]: ../adr/0030-host-apps-on-lambda-and-aurora-in-a-shared-apps-account.md#pushing-and-images
[aurora-pause]: https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2-auto-pause.html
[aurora-price]: https://aws.amazon.com/rds/aurora/pricing/
[lambda-states]: https://docs.aws.amazon.com/lambda/latest/dg/functions-states.html
[lambda-price]: https://aws.amazon.com/lambda/pricing/
[cf-oac-lambda-web]: https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-lambda-web.html
[ecr-price]: https://aws.amazon.com/ecr/pricing/
[aws-aup]: https://aws.amazon.com/aup/
