# Changelog

All notable changes to Leverage are recorded in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and the project will follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html)
once it makes its first release.

Entries for the next release wait in [changelog.d/](changelog.d/README.md),
one file per pull request, until `scripts/changelog.py --release` folds them
in here; `python3 -I scripts/changelog.py --render` shows the section they
make.

## [Unreleased]

## [0.1.0-beta.11] - 2026-12-07

### Added

- A live app's card can offer Rename, which asks for a new name's prefix,
  shows the address it gives and says the old address and QR code stop
  working for good. It shows only while the server's renaming setting is
  on, which is off in every public build (FR-205).
- The card records a live app's new address after an admin renamed it,
  and the task log says who renamed it (FR-205).

### Fixed

- Deleting a hosted account no longer goes ahead while Stripe would still
  bill any of its subscriptions. The service records one subscription per
  Stripe environment, so the deletion, the admin Delete included, now lists
  every subscription of the account's Stripe Customer before it goes on,
  and is refused while any would still be billed, or, when Stripe cannot
  answer, to be tried again. An `incomplete` subscription counts as billed,
  since its first invoice can still be paid. An account with a live Stripe
  Customer waits while the service is not on live keys.
- With `STRIPE_ACCOUNT_ID` set, the deletion relies on a subscription list
  only while the key's Stripe account is that one; a key that cannot read
  its account refuses. The account read is kept ten minutes per process.
- A Checkout an earlier release marked complete without its subscription is
  read from Stripe before the account is deleted, whatever subscription
  rows the account has: each completed attempt now names its subscription.
  A session Stripe twice says it does not hold no longer refuses the
  deletion forever. A Customer Stripe does not hold either counts only on
  the Stripe account `STRIPE_ACCOUNT_ID` names (FR-086).
- `bin/restore --replace` no longer leaves a moment with no workspace
  database: the live database is set aside and the restored one takes its
  name in one transaction, and the set-aside copy is dropped afterwards.
  The next restore clears up what an interrupted one left behind.
- Claiming a review and submitting a task no longer read the provider rule
  once per open review or ask every connected reviewer while every other
  command of the workspace waits for them. With 50 agents, a review claim
  and a submit each hold the workspace about half as long (#369).
- The hosting service wakes the shared apps database once a day, so it is
  never paused for a whole day. After a longer pause its wake took 75 to
  113 seconds, and a hosted app's first visit could fail (ADR 0030, Waking
  and warm invokes).
- When Stripe still bills a subscription that Leverage for Mac doesn't show,
  so the account can't be deleted, the web deletion page now offers to open
  Stripe's billing portal, which shows your Stripe subscriptions, and the
  refusal's message says how to get there. Nothing is cancelled for you.
- A deletion refused because a subscription's first payment is still
  pending now says so, and that Stripe ends the subscription in about a day
  if it stays unpaid, instead of asking you to cancel a subscription the
  app doesn't show.
- The operator step that closes every Checkout request before a rollback
  now goes on past one account it can't close, closes the others, and
  still fails at the end.
- The web page that refuses to delete an account for a subscription waiting
  for its first payment now also offers Stripe's billing portal, and no
  longer promises that deletion will work after a day.
- Closing Checkout requests before a rollback goes on past an owner whose
  Stripe call fails, as it does for the other failures, and still ends with
  an error.
- The web page that refuses to delete an account for a running or pending
  subscription no longer tells the owner to sign in and choose Delete account
  on the page they are on; it points to the billing portal button below. The
  admin's message for a pending first payment now says the owner can see every
  subscription in Stripe's billing portal if deletion is still refused.
- Closing Checkout requests before a rollback says the Stripe key was refused
  and must be checked, rather than to run it again in five minutes, when
  every failure was Stripe refusing the key.
- Once the account service runs on a live Stripe key, deleting an account
  that still has a sandbox Stripe checkout open is refused until Stripe has
  closed that checkout by itself, in about a day. Before, the deletion removed
  the checkout's records without closing it, since the live key cannot.
- Deleting an account that has a live Stripe checkout open while the account
  service has no live Stripe key is still refused, as the service cannot close
  that checkout. The web deletion page and the admin page now say why (the
  service must be back on a live key) instead of "try again in a few minutes".
  The Mac keeps its own fixed text for this refusal. The refusal keeps its
  code.
- On the Mac app, restoring a backup no longer fails at its last step, and
  an upgrade no longer leaves a full copy of the workspace database behind.
  The app's PostgreSQL has no `dropdb`, so databases are now dropped with
  `psql`. When it opens an existing workspace, the app drops the copies
  earlier versions left, but only those whose every event the workspace
  still holds, and logs each one it drops or keeps.
- When no reviewer may take a waiting review and the app runs the
  reviewers, a submit and a seat, rule or account change no longer read
  each reviewer's logins while every other command of the workspace waits
  for them (#369).
- A claim, a review claim and a submit read the workspace's enabled rules
  once instead of five to nine times while every other command of the
  workspace waits for them (#369).
- When no reviewer may take a waiting review, a submit and a seat, rule or
  account change no longer read the task's builders and the provider rule
  again for each connected reviewer while every other command of the
  workspace waits for them (#369).
- A task made Ready no longer reads every builder's logins and the task's
  needs once per builder while every other command of the workspace waits
  for it. Completing a contract with 50 builders sends 68 statements
  instead of about 360 (#379).
- A task made Ready in a project at its budget, with the budget rule on,
  no longer asks the rules once per builder while every other command of
  the workspace waits for it. Completing such a contract with 50 builders
  sends 69 statements instead of 216 (#379).
- A plan change, cancellation or resume that Stripe applied but whose answer
  was lost is now recorded in billing history as made by the admin or
  customer who confirmed it, also when that confirmation is sent again, or
  a new review made, before Stripe's event arrives. It was recorded with an
  unknown actor.
- A new account service database, such as a new stack or a rebuilt one, now
  gets the Starter, Plus and Pro plans from `STRIPE_PRICE_STARTER`,
  `STRIPE_PRICE_PLUS` and `STRIPE_PRICE_PRO`. The release job
  `infra/accounts/run-job.sh migrate` runs `accounts:seed_plans` after
  `db:migrate`, and `bin/rails db:prepare` seeds the same plans. The
  database had no plans, so billing stayed off until an admin made them.
  A database that has plans is not changed.
- An older Share on or Share off can no longer overwrite a newer one when
  the two reach the hosting service out of order: each Share carries a
  change sequence from the server, and the hosting service ignores one
  older than the last it applied (FR-187).

## [0.1.0-beta.9] - 2026-12-05

### Added

- The account service alerts the operator when signup is throttled or SES
  reports a bounce or complaint for Leverage account mail.

- Public Mac builds carry the hosting service's receipt public keys and
  pass them to the local API, so Deploy a live app can finish with a
  checked receipt now that the hosting service's verification deployment
  has passed its isolation and placement checks.

- Operators can export and fence an installed beta workspace for same-schema
  runtime staging, retry an interrupted export, and reopen the original beta
  before enabling a verified destination with its staging receipt.

- The public app offers to move the Docker beta's workspace into its native
  workspace, in the support folder they share, unless the native workspace
  is marked as having data. With Docker Desktop running, it fences and
  exports the beta, restores and replays the copy on the Mac's own
  PostgreSQL and opens it only after the beta records the handoff. A beta
  whose migrations are the earliest of the app's, as v0.1.0-beta.8's are,
  is migrated in that copy before the replay; a beta newer than the app, or
  with a migration the app does not have, is refused before anything
  stops. Until the handoff the owner can reopen the beta as it was, or
  leave it and start a new workspace in the same start, without Docker
  unless the beta's settings were already parked. The beta's volume and
  backups are kept, and a native workspace with data is never replaced or
  set aside, even one an earlier build left unmarked. The app keeps its
  release record in a folder of its own, so a beta in the same support
  folder keeps answering.

- Every builder run on a task now has a run record, and an agent the app
  runs records its transcript as it works: prompts, the agent's text, and
  the tool calls and results its tool's output shows. After a limit or a
  sign-out the next run's briefing lists the earlier runs with links to
  their transcripts, which it may open without asking the interrupted
  model anything. The task page shows the runs and a Transcript button
  beside each interruption (FR-199 to FR-204).

### Changed

- Pull requests run basic Linux and documentation checks. Each merge to
  `main` runs the full suite, which can also be requested on a branch.

- The hosted services, marketing site and Mac release commands verify the
  CI and documentation results for the exact commit being deployed.

- The public Leverage Mac app builds and publishes live apps with the image
  builder and registry client bundled inside it, never with Docker. If
  either is missing, the live app card asks you to reinstall Leverage.

- The release's software bill of materials lists what the app ships: its
  Ruby, OpenSSL, libyaml, production gems, PostgreSQL 17.12, image builder
  and crane, instead of the Docker API image.

- The public Leverage Mac app runs its workspace natively, with its own
  signed Ruby, Rails and PostgreSQL, and no longer needs Docker. It keeps
  the workspace in its ordinary support folder and stops it when the app
  quits. A workspace an earlier beta kept in Docker is not opened by this
  build.

- The release's software bill of materials also lists the libraries
  compiled into its gems (libpq, OpenSSL, MIT Kerberos, libxml2, libxslt,
  zlib, libiconv, libgumbo and libev) and the Bundler that Ruby ships.

- When an approved build is missing, for example one approved while
  Leverage built with Docker, the live app card says so. Send the task back
  for rework and approve the new build.

### Fixed

- Mac builds that bundle their own image tools now ask you to reinstall
  Leverage if a required executable is missing or lacks permission to run.

- A deploy whose approved image is missing or damaged on this Mac now asks
  you to send the task back for rework before any upload starts, in Mac
  builds that bundle their own image tools.

- Rebuilding an app whose kept image on this Mac was damaged now replaces
  it instead of failing every build.

- Stop, and turning an agent off, now stop an agent the app was moving to
  another login at that moment. Before, the move could start the agent
  again on the new login, where it kept running after the Stop.

- Hosted apps: the operator's guardrail check compares each role's
  permissions with what the template declares instead of searching for
  a forbidden name. The control role may invoke only the deploy and
  teardown workers, so an invoke on every function now fails the
  check. The site unpacker and app execution roles must hold exactly
  their template's permissions, and the receipt key's signing deny must
  name this account's deploy role.

- Hosted apps: the hourly figures no longer lose views when folds are
  missed. The service records the last date whose views were counted
  whole. The next fold counts from that date's midnight, reaching back
  at most 13 days, within the router log's 14-day retention. A view
  late on Monday is counted even if no fold succeeds until Wednesday.

- Hosted apps: a first deploy whose start was checking its image while
  a Waive took the whole app is no longer bound to the app being
  removed; the start is refused `app_removed`. A start whose grant a
  newer one replaced meanwhile is refused `grant_superseded`.

- Hosted apps: the minute guard's look for leftover databases, and its
  take, renewal and release of an app's lease, keep to the guard's
  deadline. The release keeps time of its own after the last drop.

- Hosted apps: the admin list and app page show no visitor figures for
  a removed app, even when an earlier release left its summary in the
  record.

- A Hosted apps reviewer can read the frozen files submitted for its task
  and record a verdict.

- A live app's push keeps the hosting service's registry login in the
  push's own Docker folder. Before, Docker could store it in the macOS
  login keychain, because the folder started with no login in it.

- The hosting service's minute database guard no longer keeps the shared
  apps database awake when no app is using it. It now sends statements
  only after a recent app request or while the database still holds a
  connection, so the database pauses and stops billing for its capacity.

- The public Mac build no longer packs the object files and debug symbols
  that Ruby's build leaves in its tree, which Apple's notarization refuses
  as unsigned code, and its packaging stops on any Mach-O file it would
  leave unsigned.

- If Leverage restarts while it is copying, building or deploying a live app,
  the task offers Try again after the usual two-minute wait.

- If the approved live-app image is lost or damaged, the owner can send
  the same task back for review and approve its replacement. An existing
  live app keeps serving during recovery.

- Reviewers of a task with a live app receive the read-only snapshot path when
  they claim a review or reopen its briefing.

### Security

- The account service image takes Debian's OpenSSL package updates when built.

- The helper removes build and upload folders left behind when it stopped
  unexpectedly, including a registry password an upload wrote there, when
  it next starts.

- The public Leverage Mac app sends a live app's registry credential only to
  Leverage's hosting registry over HTTPS. It refuses a local, private or
  ported registry before the image is pushed.

## [0.1.0-beta.8] - 2026-12-04

### Added

- Operators can stage a workspace backup for runtime migration or rollback
  into an unused database with the same migration set.

### Fixed

- A new login or API token stays usable when the helper loses the reply
  confirming that the credential was added.

## [0.1.0-beta.7] - 2026-12-04

### Added

- The admin users list shows each account's number of live apps, read for
  the whole page in one call to the hosting service, and Apps on a row opens
  the account's apps under it (AD-4, AD-6). When the hosting service is not
  set up or does not answer, the list still opens with a dash for the count.

- Start signup from the marketing homepage even when the Mac download is
  unavailable.

- Each beta release carries the CycloneDX SBOM of its disk image as the
  asset `Leverage-macOS-arm64.cdx.json`, beside the installer. The release
  command uploads it before publication, bound to the disk image's
  SHA-256, and never replaces one already there.

- The subscription state names the failed invoice of a payment that is
  due, so the Mac can tell two failed-payment reports of the same payment
  from reports of different payments without comparing amounts and dates.

- Resume a subscription before it ends or choose another plan. Admins can
  inspect billing history, change a user’s plan and revoke paid access
  with a reviewed prorated settlement.

### Changed

- Claude Code now meets the bar of both rule eval suites, "Every task needs
  specific details" and the outward action approvals, in Orchestrator and
  General mode, run on 2026-12-04 (no held-out run); the registry lists
  `claude` with `codex` and `gemini` as tested.

- Public Mac builds reach the deployed hosting service of Hosted apps: its
  control origin replaces the placeholder that never resolved. Deploy a
  live app still cannot succeed, because the receipt public keys are not
  yet in any build.

- Hosted apps: a new web app is refused at its push grant with
  `403 web_app_places_full` once every web app place the Lambda quota
  leaves is promised, with nothing made, instead of failing its deploy at
  the function step. The count changes in the same transaction that makes
  the app or marks it removed, an hourly mend corrects it from the app
  records, and a first grant that never completed gives its place back.
  Until the count is initialized a new web app's grant is answered
  `503 unavailable`; the figures function initializes it from the app
  records and fails until it has, and provisioning runs and checks it
  before the service takes traffic. A web app whose route was withdrawn
  keeps its place until its removal ends.
  The service stack takes the quota as `ConcurrencyQuota`, and
  `change-router-key.sh --migrate` takes it as `--concurrency-quota`.
  Tested against stand-ins, not on AWS.

- A mention reply whose run fails, or returns nothing the agent can post,
  ends at once. The chat shows Ask again straight away, instead of saying
  the agent is replying for up to 10 minutes. Agents end such an attempt
  with the new call `POST /v1/mentions/{id}/fail` (the MCP tool
  `fail_mention`), and the log records the attempt as failed.

- A task an agent proposes in a mention reply names its attempt
  (`attempt_id` in `create_task`). A proposal that arrives after Ask
  again started a new attempt is refused instead of using the owner's
  request.

- A mention reply's cost that could not be sent before the agent stopped
  is sent when the agent starts again, once.

- Settings groups plan features on individual cards, with No subscription
  first and offered plans in reverse customer order.

- A failed update now says which step failed, such as reaching the release
  feed, the download, verification or installation, or that this Mac's macOS
  is too old, and offers the verified download where that helps. When the
  release cannot be checked again, it says so instead of saying the update is
  no longer available. When Update App cannot install in place, it opens the
  verified download and says why, for example a source build or a copy
  outside the Applications folders.

- The deployment guide now describes upgrading the app and going back to
  the earlier build: what to keep before upgrading (the earlier image by
  its ID, the app and a dump made with nothing writing), how to name the
  installation before any command, what a roll back costs in work, agents'
  tokens and credentials, and which parts have never been run on an
  installation. The restore drill also fills a database at the schema
  before the newest migration, migrates it forward in place, and proves a
  restore with `--replace` really replaces the live database.

### Fixed

- Open on an app's admin page goes through the account service's confirmation
  too, so every admin open of an app is recorded (FR-103).

- Open on an account's apps, on the profile and under a users list row, goes
  through the account service's confirmation, so every admin open of an app
  from there is recorded (FR-103), shared apps and repeat opens included.

- An admin open is recorded with the app's owner as the hosting service
  names it, also when the owner's account was deleted after the
  confirmation was shown, and the confirmation page lets its form go on to
  the app's host.

- Open on the admin page is confirmed and recorded for the admin's own app
  too; opening one's own app anywhere else is still the owner's visit.
  Open is offered only for a live app, and the gate opens nothing and
  records nothing for an app that is not live.

- Below 48rem, a users list row's apps keep their table's layout, each
  value labelled with its column.

- A one-off backup (`bin/backup --once`, taken before an upgrade or a roll
  back) no longer deletes the oldest dump, and no longer makes the daily
  backup wait or hides a late one. Its file is named
  `leverage-<time>-once.dump`; the daily backup still keeps only the newest
  `BACKUP_KEEP` dumps of both kinds. A dump is written to a temporary file
  and published only when finished, and never overwrites a file of the same
  name.

- Stripe events about one owner's subscription that the service handles at
  the same moment no longer leave it showing an earlier state than
  Stripe's, such as a paid subscription shown as unpaid or as a declined
  payment.

- Reopening a paid Checkout while Stripe's completion event is being
  handled no longer fails on a database deadlock.

- A Checkout whose answer from Stripe was lost, or whose handling stopped
  before the answer was recorded, is asked for again exactly as it was
  first sent, so Stripe answers the session it already created instead of
  creating a second one. A Checkout made before an admin changed the
  plan's Price is expired, also when its page was already open, and the
  owner's Checkout opens at the plan's Price now. Stripe's Checkout page
  is where the owner sees the price they pay.

- A Checkout that Stripe failed no longer stops the owner from choosing
  a plan, cancelling the Checkout or deleting the account.

- Choosing two different plans at the same moment leaves the later
  choice's Checkout open instead of an error, and cancelling a Checkout
  no longer closes one chosen a moment later on another Mac.

- Deleting an account no longer asks Stripe to create a Checkout that
  was never sent, and waits up to five minutes when one may still be on
  its way.

- An account with a live Checkout open is no longer deleted while the
  service runs without its Stripe key, and the subscription read then
  fails instead of answering that there is no subscription. Without only
  the webhook signing secret, the read still answers the subscription.

- The account service now sends the currency of a declined payment with
  its amount. Showing amounts in a currency without minor units correctly
  on the Mac is a separate change.

- An agent whose claim was still waiting on its rule check when the owner
  cancelled the task now has its next call on that task refused with
  `task_cancelled`, as the claim itself is, instead of `not_holder`, also
  when an earlier lease of that agent on the task had expired.

- An agent that no longer held a task when the owner cancelled it is
  refused `not_holder`, not `task_cancelled`: after a contract edit sent
  the task back to the Backlog, after a return for rework that gave it no
  fresh lease, or once only Deploy a live app was left for the task.

- The Mac beta release checks the whole migration history of `main` before
  it saves a checkpoint, so a rejected commit no longer holds back the next
  run. It stops on a withdrawn build before registering it, and records a
  legacy release as complete only while all three of its files are the
  ones it verified. CI judges each pull request's migrations against its
  base and replays the history on every push to `main`.

- Edit contract keeps a task's Deploy a live app when its description or its
  place among the actions changes. It used to replace the action. The
  hosting service binds the task's app to the action of its first push
  grant, so it then refused the next deploy `binding_mismatch` and left the
  place reserved with no action that could take it down. A waived deploy
  whose removal is still pending or failed is kept the same way, so Try
  again still works.

- Approving Deploy a live app, from the Live app card or Needs you, now
  names the image digest shown. The server refuses an approval for any
  other image, and one from an earlier version of the app, which named
  only the action.

- A teardown of a waived Deploy a live app that the helper never answers
  now ends in Live app change failed with Try again in every task state,
  Backlog to In review included, instead of waiting for ever.

- Let it through once on a check that stopped Deploy a live app runs the
  checks in force first: one you turned on while the deploy was stopped
  stops it again before it reaches your approval.

- Every Live app card button that answers a Needs you item names that
  item, so a Waive or Try again clicked on a card a retry has already
  moved on from is refused instead of acting on the new build.

- The contract editor shows the server's reason when it refuses an edit,
  such as removing Deploy a live app while its app may still be online.

- Adding Deploy a live app back to a task whose earlier deploy's app the
  hosting service had and took down is refused, with a reason, since that
  deploy could never run; add a new task instead. A deploy whose teardown
  found no app can be added again.

- The Live app card's Remove app and Return for rework send the item they
  were clicked for, even if the card changes while you confirm, and
  Return for rework asks which criteria to reopen, as Needs you does.

- While your rules still check a deploy, the Live app card says so
  instead of offering Approve deploy and Stop.

- A Live app card button acts only on the card you clicked: if the deploy
  moved on meanwhile, such as a confirmation arriving while you confirm
  Remove app, nothing is done and the card says to look again.

- A Share asked for before a task was cancelled, that the helper never
  answers, now ends in Live app change failed instead of waiting for ever.

- The helper's clean-up after an app is removed takes only the snapshots
  and images that app had, so a deploy added again keeps its own.

- The Live app card of a cancelled task whose app is still online offers
  Share off, when the app is shared, and Remove app, so a change that
  failed after the Cancel can be made again. Share on is not offered
  there.

- A second Share or Remove app asked for while the helper still makes
  one is refused, so two windows cannot queue two changes of one app.

- A Live app card command that does not say which card it was chosen on,
  as v0.1.0-beta.3 to v0.1.0-beta.6 send them, is refused with a reason
  that says to update the app. Choices in Needs you still work.

- When a Share change ends without a confirmed result, the Live app card
  says it could not confirm who can open the app and offers Make private,
  also on a cancelled task. If the hosting service says the app is
  shared, the card shows it as shared.

- The helper never follows a link when it lists or deletes snapshots: a
  snapshot folder that is a link is refused, and a link inside one is
  removed without touching what it points to.

- A clean-up note the helper cannot read deletes nothing; the clean-up
  stays pending and is reported.

- The helper's clean-up after an app is removed records what it has
  already deleted and what a later deploy made, so a deploy added again
  with unchanged work keeps its snapshot and image, and a folder it could
  not read is tried again instead of being left.

- A Share that timed out can no longer be made after a later Make
  private: the helper asks the server whether a Share is still wanted
  just before making it, and a new change waits until the helper has said
  the earlier one stopped.

- After a Share the helper checks what the hosting service holds, and
  reports the change failed when it is not what was asked.

- A Share left unfinished when the helper starts again opens Live app
  change failed instead of failing without a word.

- The helper's snapshot clean-up works on the folder it opened, so a
  folder swapped for a link meanwhile is never followed.

- The Live app card drops an earlier read that said the app was shared
  once a newer Share result is recorded.

- A change whose pickup never reached the helper no longer blocks Make
  private and Remove app after it times out: only a change the helper
  said it had started is waited for.

- When the helper says a timed-out change stopped, Live app change
  failed opens again, so an open Live app card offers the change again.

- The helper asks the server whether a removal is still wanted before
  each time it asks the hosting service for it, as it does for a Share.

- The helper takes a snapshot inside the folder it opened, so a task
  folder swapped for a link meanwhile never costs the reviewed copy.

- A clean-up note that lists a name no snapshot can have deletes
  nothing.

- The Live app card ignores an older answer from the hosting service
  that arrives after a newer one.

- The Live app card's Approve deploy and Stop send what the card showed
  when you clicked, so a refresh just before the request goes out can no
  longer approve or stop the next image. Stop on a deploy now names the
  approval item and the digest shown, as Approve deploy does.

- Let it through once on a check that stopped Deploy a live app no longer
  approves the deploy: it asks for your approval of the image, with its
  digest, in Needs you.

- Edit contract and Complete contract refuse to remove Deploy a live app,
  and say why, while the hosting service may hold a place for its app or
  is still taking it down. Cancel still takes the app down.

- A waived Deploy a live app stays waived through a rename or a reorder of
  the contract, whether or not its app was already taken down.

- Try again on a failed teardown of a waived deploy works in Backlog,
  Ready, Working and In review too, and Cancel asks for that teardown
  again instead of leaving the app with no way to remove it.

- The setup spotlight lights the finished task on the task board, as a card
  in Board and as a row's title in List, once the board shows it Done.
  Before, it was never lit, and when setup learned the task was Done before
  the board did, the board scrolled to the card in the Working lane and left
  it out of view once it moved to Done. After Not now or Escape, changes to
  the board no longer scroll it back to the task.

- The spotlight's note moves to a side with room, above the control if need
  be, instead of covering the lit control or its arrow.

- The spotlight waits while Manage labels, a view's settings or a task's
  labels are open on the task board.

- The subscription read serves the saved subscription when a refresh
  keeps being overtaken by other writes, instead of failing.

- A record conflict while handling a Stripe event now answers an error, so
  Stripe delivers the event again, instead of being taken for a repeat.

- Asking whether Checkout is blocked no longer writes; the refresh that
  learns a subscription ended schedules the inspection.

- The helper now stops when it is asked to stop just after it starts. On
  Linux it could miss the stop and run on until it was forced to end.

- Hosted apps alarms now fire for the failures the router, control API,
  admin API and deploy worker handle themselves, for every hosting
  function's errors, for a database guard that stops running, for the
  shared cluster's connections, and for web app places near and at the cap
  the Lambda quota sets. The operator guide's router key change no longer
  leaves hours of refused requests, and its spend procedure locks the
  account behind an app before taking the app down.

- A note written on one failed payment no longer moves to a later one
  of the same plan, amount and dates, which is announced as its own.

- A subscription entry kept on this Mac whose status disagrees with the
  failed payment and notes it holds is copied aside and kept as it was,
  not replaced.

- Deleting a Leverage account leaves the offline access of another
  account on the same Mac as it was, and the Sign in screen says the
  account is deleted also when the workspace locked before the
  confirmation arrived.

- A workspace no longer opens offline for another Leverage account's
  sign-in: the Mac's offline lease names the session it was granted to.
  The first launch after this update needs the internet once.

- A sign-out or an expired offline lease keeps the workspace closed after
  a restart, also when the Keychain could not save it, when the app quit
  while the Keychain was answering, or when the saved record cannot be
  read. A record that cannot be read no longer signs the Mac out of its
  offline time. When a sign-out could not be saved, including a Leverage
  account session the Mac could not forget, the Sign in screen says so,
  at later launches too.

- Once a session ends, by Sign out or any other way, no request of it
  starts, billing and hosting calls included, while the device sign-out
  after a locked workspace is still sent. Billing, hosting and account
  deletion are sent only with the Leverage account session the open
  workspace was opened with.

- Notes on a failed payment that came from an earlier build are no longer
  shown, notes the owner wrote are kept with the payment they were
  written on, a subscription state the Mac could not save is saved
  again, a failed payment is announced once, also after an update, and
  an earlier build run again no longer hides notes written by this one.
  A slow answer of the subscription service no longer replaces a newer
  one, also when the two were sent at the same time, and no saved state
  replaces a note: notes stay with their failed payment, and anything
  kept on this Mac that cannot be read is copied aside and kept as it
  was, never written over. Two failed payments of the same plan and
  amount are told apart by their invoice, so the second is announced
  and has its own notes.

- Deleting the Leverage account revokes this Mac's offline access also
  when the confirmation arrives after the workspace closed, and also
  when the owner signed in to the account again meanwhile. A Keychain
  that cannot be read for a moment no longer leaves the Mac at Sign in
  once it answers.

- Hosted apps: the hourly repair of the edge no longer publishes a shared
  static site's previous files after a redeploy or a Waive deleted them,
  and no publish of a prefix lands after its files are gone.

- Hosted apps: Waive of a redeploy that was still publishing its version
  or unpacking its files waits for that work and then removes it, so
  nothing is left behind until the app is removed. This includes the files
  of a static redeploy whose unpacker never answered.

- Hosted apps: a deploy's switch is no longer sent after its 15-minute
  deadline, and a switch whose answer was lost is read back instead of
  failing the deploy.

- Hosted apps: a deploy whose start answered nothing is answered when the
  start is repeated, and a second delivery of the deploy worker stops
  while the first runs the deploy.

- Hosted apps: Waive finds a grant however long after its issue, also
  one whose push failed, and a grant the app does not know is refused as
  `grant_not_found` rather than as a missing app.

- Hosted apps: a static deploy that fails because the site unpacker was
  throttled or never answered is logged and raises an alarm.

- Hosted apps: changing the router's key no longer answers visitors 403
  while CloudFront moves to the new origin header. The router reads its
  key at a version the service stack pins, refuses to start without a
  valid current key, and accepts the previous version's header until the
  distribution is deployed. `infra/hosted-apps/change-router-key.sh`
  carries out the change, keeps each version in use under a retention
  label of its own, no longer needs one operator at a time, goes back to
  an earlier key with `--to`, and with `--migrate --artifact-key` moves a
  stack made with key slots, from either slot, to the new package.

- Hosted apps: a Waive on an app that has never been live keeps a failed
  deploy's database for a newer grant only while that grant is still the
  app's newest and not revoked. When a grant without a database replaces
  it before the Waive ends, the Waive drops the database, so a later
  deploy no longer finds rows the owner waived.

- Hosted apps: a Waive asked again after its removal began answers that
  removal as recorded, never done because the deploy before it was
  waived meanwhile. It decides from the grant, the deploy and the app
  read as of one moment, and a Waive that revoked its grant and stopped
  before recording its removal starts that removal when asked again.
  Its revocation is written only while what it decided from is
  unchanged, so two Waives of one deploy never disagree about whether it
  stays, and a Waive that finds the app being removed answers that
  removal, never done.

- Hosted apps: the hourly figures no longer write back the daily figures
  or the 7-day summary of an app that was removed, also when the removal
  ends while they run; a removed app an admin made private shows no
  visitor figures, and its daily figures are all deleted. A figures
  write that meets another write is tried again, and the run goes on
  with the other apps before it fails; an app whose daily row was not
  written keeps its earlier summary. The admin page shows a removed
  app's daily views as 0.

- Hosted apps: the minute guard asks the time before and after it renews
  an app's lease, counts the CloudWatch read in its run, and gives each
  drop of a leftover database only the time left, cutting off a
  statement that answers later; taking the lease, with its fence, keeps
  to the same time.

- Hosted apps: the operator's guardrail check accepts a stop budget
  notification whose threshold type Budgets leaves out as the default
  percentage, and expects the control role to hold exactly the edge
  writes managed policy its template attaches, so it no longer fails a
  correct deployment. It checks that policy's ARN and the document of
  its default version against the template, not only its name.

- Hosted apps: the hourly figures no longer cut a day's views short. A
  fold that reads only part of its oldest UTC day leaves that day's
  count as it was, so a morning's views are no longer lost two days
  later.

- Hosted apps: a deploy is no longer started for a grant that was waived
  before its deploy began, also when the Waive came while the start
  was checking the image; the start is refused `grant_superseded`.

- Hosted apps: the admin list of an account's apps shows an app just
  removed as it now is, with no visitor figures.

- Hosted apps: the operator's guardrail check fails when an AWS call it
  reads fails, rather than reading an empty answer as one with nothing
  forbidden in it.

- The account service now pins the Stripe API version its webhook endpoint
  is created at, and a test fails if the stripe gem's own version moves.

- Rebuilding the app from the same source no longer replaces the API image
  an earlier build starts, and `scripts/build_app.sh --no-image` names the
  image the last full build made, or stops and says why.

- A source build of the app tags its API image with its own source, so
  building a later source no longer replaces the image an earlier source
  build starts.

- Hosted apps: waiving or cancelling a deploy that never started now asks
  the helper to remove the app its push grant may have reserved, also
  after a Return for rework, and a removal that waits when the helper
  restarts is asked for again; the helper never removes a task's app while
  a deploy of it is being granted (FR-180).

- Hosted apps: Share and Remove app report their progress while the helper
  works, so a removal that takes minutes no longer shows "Live app change
  failed" before it succeeds; a slow push grant is covered too, and the
  Mac reads those reports (FR-187).

- Hosted apps: a removal whose grant the hosting service no longer knows
  is never reported done while the app is still there, and a waived
  deploy whose snapshot failed after a Return for rework still asks for
  its reserved app's removal (FR-180, FR-187).

- Hosted apps: the helper snapshots only the task's own folder, opened once
  and read without following links, at most 100,000 entries and 1 GiB,
  keeps the one snapshot the server recorded, removes a copy it refused,
  builds an image in the task's turn so a removal never misses it, and
  removes the task's snapshots and local images once it has no app,
  trying again later when Docker is not running (FR-172, FR-173).

- Hosted apps: Waive of an update that went live and then failed puts the
  version that was live before back, with its database, instead of
  leaving the failed version serving. A later deploy is never undone.
  This also works after the Mac refused a signed receipt: a redeploy
  keeps the version it replaced until the next deploy.

- Hosted apps: Waive stops a deploy that is still queued or running, so it
  never goes live afterwards, and a retried deploy that already went live
  does not run its migration and health check again.

- Hosted apps: Waive of a first deploy no longer removes the whole app
  when a newer deploy went live meanwhile, and an image the live version
  would go back to on a Waive is kept.

- Hosted apps: a deploy's switch moves the route and the app's live
  version together, so a failure never leaves visitors on a version that
  is being deleted.

- Hosted apps: a failure deleting the previous version no longer fails a
  deploy that is live and signed, and a redeploy keeps the previous
  version and files until no router and no edge location uses them.

- Hosted apps: an image is no longer deleted while a newer grant for the
  same digest may still deploy it, and two deletions of one image cannot
  let a grant through while either may still land.

- Hosted apps: a shared site's old files are deleted only once the edge
  store itself no longer names them.

- Hosted apps: a deploy that has not reached its switch 15 minutes after it
  started fails instead of going live after the Mac reported it failed,
  and a deploy whose worker stopped ends failed even if nobody reads it.

- Hosted apps: a removal or cleanup whose worker failed every attempt is
  started again by the next Remove app, Waive or Take down, or by the
  hourly sweep, instead of staying unfinished.

- Hosted apps: a new app's place, name, task binding and record are written
  together, so a failed write leaves no place taken, and the repository is
  made on every grant, never after the app's removal.

- Hosted apps: a deploy or removal of a live app whose database has gone
  to sleep now waits up to a minute for it to wake, instead of failing
  at once. The infrastructure keeps the guard on where app functions run
  attached whenever the network is set up, and refuses a network with one
  apps subnet.

- Hosted apps: an app removed, or an account deleted, while a deploy of
  it is running no longer leaves its database, login, function or site
  files behind, and the removal is finished even if it failed meanwhile.
  The address stops answering before anything is deleted, a removal waits
  until a static site's files can no longer be written, and a deploy
  whose app was taken down before its receipt was stored ends as failed.
  A deploy's health check no longer passes on an answer that arrives
  after its two minutes.

- Hosted apps: the guard on where app functions run is given the
  network's IDs by `attach-placement-guard.sh`, which reads them from the
  network itself and can check them, instead of being typed.

- Hosted apps: every operation on an app's database and login runs under
  one fenced lease per app, which the cluster also checks, so two
  deploys, a deploy and a Waive, or a Waive and its redelivery can no
  longer drop or take over a database another deploy uses. A database is
  made sealed under a name of its own, owned by the administrator, and
  published as the app's only by one fenced rename and change of owner,
  so nothing a stopped worker makes is reachable; the minute guard
  drops what one leaves, and a Waive or removal is not done while a
  database of its grant may still appear.

- Hosted apps: once an app has been live, a Waive never drops its
  database or login, so it can no longer drop data a live version
  stored; and once two deploys have been live on it, removing one of
  them never takes the whole app. What a failed deploy made on such an
  app stays until the app is removed. Removing the only deploy an app
  has been live through (a first deploy whose receipt was refused)
  takes the whole app and releases its place. The last Waive of an
  app takes it in one recorded step that a retry finishes, and is not
  answered done before the app is gone, also for a static site. A
  Waive whose write is refused reads the app again instead of taking
  the refusal for a reason to keep a database (ADR 0035).

- Hosted apps: a redeploy keeps the password of every version that
  serves or may be put back, also during a wrong-image repair and on a
  second delivery, and the size cap is decided from the database's size
  and the login's connection limit under the same lease, so a deploy no
  longer reopens a database the cap closed, a failed record write
  cannot leave an oversized database open, and a close that stopped
  half way still ends the sessions left. A version whose environment
  Lambda could not read is never taken for one without a credential.

- Hosted apps: the router reads a route to an app's function again
  before every call, so a withdrawn route is never served from its
  cache, even when the rejected version could not be deleted.

- Hosted apps: the hosting service's first deployment is this release
  or later and it is never rolled back below it; an app record of
  another format is refused, and the scheduled jobs leave every row
  of it alone and admit no new web app until they have recounted.
  Rolling back across a later change of the record format is an
  operator procedure in the infrastructure README.

- Hosted apps: reading a deploy's status no longer fails a deploy of
  an app this release may not work on, and the minute guard no longer
  lets drops that keep failing hold back another app's clean-up.

- Hosted apps: a Waive's database drop that is tried again checks that
  the database is still its grant's and unused before any statement, so
  it never removes one a later deploy made or went live on; it also
  removes what its own grant's unfinished deploy made.

- Hosted apps: a deploy that has been superseded never takes over the
  database or function a newer deploy is making, a deploy whose claim
  on them is taken over fails instead of going on, and an ownership
  record from the first release counts as unsettled, not as ownership.

- Hosted apps: the route away from a version found running another
  image is tried again when it meets another write, and the web app
  places are recounted after every deployment of the hosting service,
  a rollback and a deploy of an earlier release included, before a new
  web app is admitted.

- Hosted apps: the hourly figures fail whenever their pass over the web
  app places fails, and a transactional read that meets another write
  is retried instead of answering 500.

- Hosted apps: a deploy found serving another image has its route
  withdrawn in the same write that records it, before the earlier
  version is put back, so the wrong image stops serving even when the
  restore has to wait for the next try.

- Hosted apps: the web app places' count is initialized by one pass at a
  time, recounted under each new release of the hosting service before
  it admits a new web app, compared hourly with a full recount and
  repaired when they differ; a removal of an abandoned reservation no
  longer takes its place again.

- Hosted apps: a Waive never removes a database another grant made
  after the waived grant's own attempt failed, and it removes the
  database and login the waived grant made when the live version does
  not use them.

- Hosted apps: a web app's new version is published only from its own
  deploy's code update and is checked to run that deploy's approved image
  before anything calls it. When two deploys of one app cross, the one
  whose function another deploy changed fails `function_failed` with a
  named message and nothing switches, so a receipt never names an image
  the app does not run. Tested against stand-ins, not on AWS.

- Hosted apps: a Waive takes only what its own grant made. The app records
  which grant's deploy made its database and its function, so a Waive of a
  later grant whose push failed no longer drops the database of a first
  deploy whose route was withdrawn; the app keeps its place.

- Hosted apps: a version that was to go back but runs another image is
  recorded and deleted once no route names it, so a router that cached it
  stops calling it at once. A switched version Lambda no longer has is
  repaired like one that runs another image, rather than answering 502.
  The hourly sweep checks a switched deploy that still owns the live route
  however old it is, and its teardown worker only checks and repairs: it
  never fails a running deploy for want of receipt keys.

- Hosted apps: a version put back from an older deploy record keeps its
  grant's manifest, and the admin page shows its unknown deploy time as
  "Unknown" rather than "Not deployed". Tested against stand-ins, not on
  AWS.

- Hosted apps: a deploy found, after its switch, to serve a version that
  runs another image no longer leaves that version serving. The version
  live before it is put back only when its own image is verified and it
  was neither waived nor found wrong; otherwise the app's address answers
  "No app here" until the next deploy, and a Waive still keeps an earlier
  deploy's database. A repair that fails is tried again until the route is
  safe, and routers stop calling the rejected version at once. Tested
  against stand-ins, not on AWS.

- Removing a failed deploy no longer makes the Live app card say the app
  is gone when a retried deploy went live in the meantime: Share and
  Remove app stay on the card.

- A Share or Remove app result the helper could not send while Leverage
  was out of reach is kept and sent once it answers again, instead of
  being dropped after thirty tries.

- Live app change failed no longer opens again for a teardown that a
  later teardown already finished.

- Removing a deploy the hosting service no longer has a grant for
  finishes when its app is already removed, instead of failing on every
  try.

- Remove app retries the selected deploy when several teardowns failed.
  Cancel keeps each outstanding teardown until the helper settles it.

- The helper checks that the snapshot it reports is the folder whose
  bytes it hashed. Retrying unchanged work repairs a damaged cached copy.

- A clean-up note that lists a snapshot or image both to remove and to
  keep deletes nothing. The helper cleans up Docker tags that differ
  in case separately.

- The website's installation help no longer says a beta may not be available
  or that sign-in is offline, now that the Mac download and the hosted account
  service are live.

- A Mac build with no subscription service no longer reads or rewrites the
  saved subscription or plan list of the public build. It shows no
  subscription and no plans from the first moment, and the saved failed
  payment, notes and plans stay on disk.

- A workspace that already held a login, an agent or a task when it first
  got onboarding no longer opens the setup assistant later, even after
  everything in it was removed (OB-6). With no setup choice kept and
  nothing in the workspace, the app reads the workspace's log once: a
  login, an agent or a task there means the workspace was emptied, so it
  gets the checklist. A token added before tokens had a per-run spend
  ceiling looks like a login in that log, so a workspace that held only
  such a token also gets the checklist.

- A workspace whose only credential is an API token is new: it opens the
  setup assistant on Welcome, and the login screens show and count only
  logins (OB-3, OB-11, OB-13). The Agents screen still offers a working
  token.

- Once setup is over, the app no longer reads the logins, agents and
  tasks for setup, at launch, when the window is opened again, or after a
  read that was in flight when the checklist was hidden (OB-9).

- On the second-login screen, the tile of a provider that already has a
  login still says which tool it runs in, and Gemini's still says it
  builds but does not review yet, beside "Already added" (OB-12, OB-13).

- The setup spotlight steps aside while any sheet, popover, confirmation
  or alert is open over the window, including those of the task board,
  the side pane, Credentials, a task's page, Rules, Imaginarium,
  Projects, Chat, Needs you, Analytics and Subscription, while the
  command menu is open, while Export Workspace shows its folder chooser
  or its result, and while the updater's failure alert shows. It comes
  back once the last one closes (OB-34).

- Agents and Credentials now show how many agents or API tokens there are
  beside "Over your plan's N", instead of the plan's count alone (FR-194).

- The provider rule now keeps a removed credential's provider in a task's
  build record, so a reviewer of a provider that built the task, by handoff
  included, is still refused after the owner removes that credential.

- Signing in to open a private hosted app now ends at the app in browsers that
  check form-action on redirects, such as Chrome. The password page keeps
  allowing only this service, and each sign-in page carries its own visit, so a
  second tab cannot change where the first one goes.

- The setup checklist scrolls the last finished card on a tall task board
  above a persistent horizontal scroll bar before showing its note.

- When macOS keeps scroll bars visible, the setup spotlight scrolls the
  entire finished task card into view on the board and hides the note
  when the card is scrolled partly out of view.

- When the subscription service no longer accepts this Mac's sign-in, the
  Mac returns to Sign in, as it does when the account service refuses it,
  instead of showing the saved plan as current. This Mac's offline access
  is revoked even when its Keychain record cannot be read at that moment.
  A network failure, or a Keychain that cannot be read for a billing call,
  still keeps the saved plan and the session.

- The subscription saved on the Mac is shown only to the Leverage account
  it belongs to. It is hidden, not deleted, after any sign-out and from
  another account, and comes back with the owner's notes on a failed
  payment when the same account signs in. Notes saved by an earlier
  version are kept and go to the account that same failed payment is due
  for. A billing action or plan check whose sign-in ended sends nothing,
  and Start agents, Connect and Add token stop.

- The Subscription page shows receipts, the next payment and a declined
  payment in the currency's own units: a receipt of 1500 yen reads ¥1,500,
  not ¥15, and a next payment in another currency is shown as the service
  reports it instead of the plan's price. A fraction is no longer rounded
  away: 123456 forint minor units read HUF 1,234.56, not HUF 1,235.

- The account service names a declined payment's currency, and the
  Subscription page and Needs you show the amount in it; a service that
  names none is read as dollars, as before.

- A plan that takes its amount from a Ugandan shilling Stripe Price, which
  Stripe carries in hundredths, stores it in whole shillings, as plans
  typed by hand always have: a 5,000 UGX Price is stored as 5000, not
  500000. Saving a plan on the admin page reads its Price again, so a
  shilling plan stored before reads right once it is saved. A next payment
  Stripe previews in shillings is read in its hundredths, beside the plan's
  price in whole shillings: both read UGX 5,000.

- Saving a plan writes its Price, currency and amount together, so two
  admins changing a plan's Price at once cannot leave one Price's amount
  on the other.

- The admin form's amount field lists the currencies entered in whole
  units; every other one, ISK included, takes hundredths.

- Signed in to Leverage with another account than the one this Mac's
  workspace belongs to, the app no longer opens the workspace offline: it
  signs that account out and asks for the workspace's own account.

- A sign-out recorded neither in the support folder nor in the Keychain
  is reported, and the workspace is not reopened offline until the owner
  signs in again. A sign-out record that cannot be read for a moment no
  longer counts as no sign-out.

- Add token sends nothing more once the owner signs out, also while the
  app waits to send it again after the network failed.

- Notes on a failed payment that could not be read when the app opened
  are kept when the subscription service reports that payment again.

- No subscription, once the subscription service has said so, is
  remembered on the next launch.

- A build with no subscription service now says "This build of Leverage has no
  subscriptions." on the Subscription page, instead of "The plans could not be
  read" with Try again.

- A sign-out is kept across a restart even when the Keychain cannot record
  it: the Mac also records it in its support folder, and never reopens
  that sign-in offline until Leverage's server confirms the sign-out or
  the owner signs in again.

- The subscription an earlier version saved names no Leverage account, so
  it is shown to none: the file is kept unchanged, with the notes on a
  failed payment written in that version, and the subscription is read
  again from the subscription service.

- A saved subscription file that cannot be read is left as it is instead
  of being replaced, so no account's saved subscription or notes are lost.

- Add token sends nothing, not even an earlier Add sent again, once the
  sign-in it was counted in has ended.

- A subscription the Mac has not yet heard of from the subscription
  service no longer locks Chat and Analytics as No subscription would.
  Until the service answers, nothing is limited.

- The Subscription page's "Finish paying in your browser" sheet ends once
  the subscription service says the Checkout session expired with nothing
  paid, instead of waiting for ever if Checkout is abandoned; the page shows
  the plans again. The app only reads to find this out, and never ends a
  Checkout by itself. Its Cancel ends only the Checkout that sheet opened,
  never a newer one opened from another window or Mac: when the
  subscription service cannot name that Checkout, Cancel says so with Try
  again, and the sheet ends when the Checkout expires. When Checkout was
  paid but the plan does not show yet, the sheet offers Done.

- The task page's checks name the rule's wording by number and date, for
  example "wording 3 of Nov 12, 2026", so two wordings saved on one day
  read differently, and show how long a check waited and how long it ran as
  two figures, for example "waited 4 seconds, ran 8 seconds".

- A check that was tried again shows the wait and run of each try, for
  example "try 1: waited 10 seconds, ran 10 minutes; try 2: waited 10
  seconds, ran 8 seconds", not only the last try's.

- The task page's Timing section now shows seconds beside minutes and hours,
  so the step times add up to the total shown. Other screens keep their
  shorter durations.

- The task page's Before it left Ideas and Total now split a task's time as
  Analytics does: a hold that lasts past the move to Backlog counts in Ideas
  only up to the move, and an idea never moved to Backlog has all its time,
  holds included, in Ideas. The steps in Ideas are listed below Before it
  left Ideas, so a hold on an idea stays in view.

- The task page's API response gives a finish time for a rule check's attempt
  that started and then timed out before the check was queued again. It
  gave none for that attempt. The Mac app does not show this time.

- Add token counts the tokens still being checked, including one whose
  pop-up was closed during its check or whose Add answer was lost, and
  counts one Add at a time. Two Adds in the app can no longer both take
  the plan's last API token, except when a token's check was still
  running as the app last restarted, or when the count cannot read the
  server and so limits nothing (FR-193).

- Add token sends nothing when the model or the spend ceiling is changed
  while it counts, as it already did for the name and the token.

- In a public build, a refresh of the release record that fails, such as
  one that times out, while the signed-in workspace stays permitted no
  longer hides Update App (FR-001).

### Security

- The account service image upgrades `libzstd1` and shadow's `login.defs`
  and `passwd` to the versions Debian currently offers. The registry scan
  of the next pushed image shows which findings remain.

- A restore ends every owner session, agent token and helper token in the
  dump. An agent removed after the dump no longer works again with its old
  token, an owner session signed out after the dump no longer signs in
  again, and no restored agent starts until the owner starts it. The owner
  signs in again and starts or reconnects the agents.

## [0.1.0-beta.6] - 2026-12-03

### Added

- The production account service emails the operator when the site returns
  5xx, has no healthy web task, runs fewer web or worker tasks than desired,
  the mail worker stops reporting, or account mail keeps failing. The
  service stack takes a new `AlarmEmail` parameter, which replaces
  `HostingAlarmEmail`, and the hosting request backlog alarm uses the same
  topic.

- An agent the app runs on Codex or Antigravity now says on its own that
  it has an image tool, so an Imaginarium picture prompt waiting in
  Blocked goes on as soon as such an agent starts, with nothing for the
  owner to do. Whether a harness has an image tool is recorded in its
  harness descriptor (`has_image_tool`), from one real run of each on
  2026-12-03; Grok Build, Claude Code and opencode say no. The Needs you
  item "Needs an agent with an image tool" names the harnesses that have
  one.

- An Imaginarium picture prompt sent to Ready while no connected agent has
  an image tool now waits in Blocked, with the Needs you item "Needs an
  agent with an image tool", and goes on as soon as an agent declares
  `image_tool`, or the owner turns on an agent that declared it. An agent
  that connects by HTTP calls declares it with
  `POST /v1/seat/capabilities`; agents that connect through MCP cannot.

- Create a Leverage account and resend its verification email from the Mac
  welcome screen.

### Changed

- Agents the app runs now reply when you mention them in chat or in a
  task's comments, and recommend a solution in Needs you, under
  best-effort isolation (FR-131, FR-139). Claude Code, Codex and opencode
  (an API token) run with their tool's read-only flags. Grok runs with its
  plan mode, which answered a plain prompt in one maintainer run; whether
  it turns every tool off is not verified. Antigravity (a
  Gemini login) has no such flag: it runs with your own Antigravity
  settings, so its reply runs with full tools in an empty temporary
  folder. The agent's Leverage token is kept out of the tool's
  environment, but the runner that starts the tool still holds it. This
  isolation is best-effort and not verified: depending on the tool, the
  agent may still read or change files, including other tasks' work by
  their full path, run commands, load its hooks and plugins or reach its
  MCP servers. A reply and a recommendation each run in a new temporary
  folder outside the work folder. When you mention an agent, a line under
  the field says that a reply is best-effort. When several agents could
  answer as the orchestrator, one whose tool has a read-only mode is
  chosen first. A reply or recommendation that fails no longer counts
  toward stopping the agent.

- Hosted apps: at the $800 cost bar the hosting service now refuses new
  apps and new deploys, a redeploy of a live app among them, with
  `403 budget_reached`, and live apps keep serving, as the owner decided
  ("Stop new apps only"). Spend alerts go out at $100, then every $40
  through $780, then at $800, to several recipients by email and through
  the owner's SMS forwarder; none goes out beyond $800, and nothing caps
  what live apps cost past it (HA-13, HA-21).

### Fixed

- `http://accounts.ageoflever.com` redirects to `https://` with a 301
  instead of timing out.

- Hosted apps: a request Lambda throttles while an app wakes now gets the
  "Waking up" page, or 503 with Retry-After, like a request the app has not
  answered yet, instead of "Something went wrong" counted as the app's
  error (HA-17).

- An app-run agent stopped just after it started now stops and gives back
  its work. On Linux it could miss the stop and run on until it was forced
  to end.

- Allow Claude Code and Codex installation to follow their official installer
  links to the vendors' download hosts.

- See where an installation stopped, recheck its status after a timeout, and
  copy the vendor's manual install command from setup or Credentials.

- Resume, retry, rename or remove an unfinished provider login from
  Credentials, including after relaunch.

## [0.1.0-beta.5] - 2026-12-03

### Added

- Administrators can move subscription plans up or down and preview the
  offered cards from Plans. The Mac wraps the cards as the catalog grows.

- At start-up the helper deletes a saved API token or login settings folder
  that the server no longer lists, such as one a Remove or a failed Add left
  on the Mac. It deletes only what it saved for the same workspace, and
  nothing when the server lists no credential or cannot be reached.

- The account service reads `BILLING_PURCHASE_ACCOUNTS`, the service
  stack's `BillingPurchaseAccounts`, to let every account, no account or
  only listed accounts open a Checkout or change the plan from the app.
  Everything else about a subscription, and the Stripe webhook, keeps
  working while purchases are paused. The stack also passes
  `StripePortalConfiguration` to the web task (FR-009, FR-014, FR-021).

- Each plan, and No subscription, has settings for a fixed list of
  features: Agents, API tokens and Hosted apps with counts, and Chat and
  delegation, Analytics and Imaginarium on or off. The admin Settings page
  is now a Plan features grid, `GET /subscription/plans` answers each
  plan's features and the lines that describe them, and the admin Plans
  page shows those lines (FR-189 to FR-191).

- The Mac app applies the features of the owner's plan, or of No
  subscription (FR-192 to FR-197). Connect, including Start agents in the
  setup assistant, refuses a new agent at the plan's count of agents, and
  Add token refuses a new API token at its count of API tokens; each
  refusal names the count and offers See plans. Agents and Credentials say
  "Over your plan's N" while the number is above the count, and nothing is
  removed, paused or stopped. Chat, the Analytics section of the Rules tab
  and Imaginarium show a locked panel with See plans when the plan does not
  include them, and their data is kept. A build with no subscription
  service, or one that has not read the plans, limits nothing.

- The app reads the subscription and the plans every five minutes while it
  runs, as well as at start, when it becomes active and before a count is
  checked, so a change applies without a restart.

- Plan cards and the Subscription page list the plan's feature lines before
  its own lines (FR-191).

- The Settings window shows the app's version below its sections, such as
  "Version 0.1.0 (138)", and the text can be selected and copied (FR-198).

### Changed

- The Terms and Privacy pages name the operator, its address, Arizona
  governing law and the private support contact. The Help page shows the
  support address, and the home page and Terms publish an abuse address
  (FR-186). The owner approved the text on 2026-12-03 (UTC), effective
  2 December 2026.

- An Imaginarium prompt sent to Ready now builds in a new folder of its own,
  `~/Leverage/Imaginarium/<task id>`, which the app makes and sets as the
  task's work reference.

- Sending an Imaginarium prompt to Ready no longer waits for the "Every task
  needs specific details" check when the owner has not edited the prompt,
  its title or its Done when checks. Changing the Make it yours fill-ins is
  not an edit.

- An agent that connects on its own with Work on tasks off is told it may
  read the job it holds again with `claim_next_job`, which never gives it
  a new job, and an agent the owner has turned off reads Create tasks off
  in its join answer. A seat with Work on tasks off finishes the task,
  review or job it holds and takes no new work, as the owner decided on
  3 December.

- The hosting service's live apps limit for an account is the Hosted apps
  count of its plan features, replacing the one live apps per account
  setting (FR-196).

### Fixed

- A hosted web app's generated events front now answers the hosting
  service's migrate event with the body the service accepts when the
  migrations succeeded, and with a failing answer when they did not, so a
  web app with a database can pass its migrate step (HA-2, FR-171).

- Deleting an account with an open Checkout no longer holds the admin lock
  or the account's row lock while Stripe expires the Checkout, so a slow
  Stripe no longer holds up admin actions and other deletions (FR-086).

- Hosted apps: the defects the AWS spike found are fixed. The organization
  and network stacks deploy, the per-app database and login are made and
  removed on Aurora PostgreSQL 17, a migration counts as done only on the
  app's own answer that it finished, an app's database URL works with
  node-postgres, no app is given a reserved name such as `accounts` or
  `www` (HA-26), and the guardrail check follows the alarms stack's
  monthly budget.

- A seat with Create tasks that claims a job (a check, a question, an
  approval or a contract draft) can add tasks again once the job is done.
  A job claim no longer counts as the seat's latest claim when the seat
  holds nothing, so the rate and open-task limits are unchanged (UX-14).

## [0.1.0-beta.4] - 2026-12-03

### Added

- The admin page has a Plans page to add, edit, reorder and retire
  subscription plans. A plan's price is taken from its Stripe Price
  (AD-18).

### Changed

- Update App in a signed installation downloads the update, shows its
  progress, installs it and relaunches, without asking again (FR-001).

- The Subscription page reads the plans, their prices, what each includes
  and their order from the subscription service, and keeps the last list
  it read, so a plan change needs no new app (FR-007, FR-014).

## [0.1.0-beta.3] - 2026-12-02

### Added

- The Directing agents contract defines the agent floor, workspace chat,
  delegation, suggested solutions, task tags, command menu and saved views.
  Agents now shows what each agent is doing, what needs attention and what
  it could take next. Command-K or Command-F opens workspace search and
  the actions available on the selected task.

- Needs you, the agent floor and the command menu offer numbered solutions.
  Agents can suggest a response and read the owner's answer to an access
  request while the task waits. Other lets the owner answer, add a task
  comment or keep a note on the item.

- Add Blocked and Warning tags to tasks and see which tasks depend on them.
  An agent works on an open blocker before starting a criterion. The task
  page shows how the blocker was resolved.

- Mention an agent in workspace chat or task comments, reply from Needs
  you, and see who has answered. Choose which agent may take a task or
  ask an agent in chat to create a task in a project you select.

- Switch between Board and List, group and sort tasks, set workspace labels
  and save the filters you use. Views show the number of matching tasks.
  Export Workspace includes delegates, tags, labels, saved views and the
  chat messages you kept.

- The Rules tab has an Analytics section: throughput, where task time goes,
  waiting, time per acceptance criterion, reviews, rule checks,
  interruptions, spend, figures by agent, outward actions and work in
  progress, for a chosen period and project. Each count opens the tasks
  behind it.

- The account service's part of Hosted apps: a signed-in owner or admin
  opens a private app through the gate with a one-time code, an admin's
  open is recorded, and the gate's refusal shows the abuse address
  (FR-182, FR-186). The hosting service checks Mac sessions, reads the live
  apps limit and redeems gate codes, each call authenticated by its AWS
  role through STS (FR-183).

- The admin page lists an account's apps, shows an app's owner and
  figures, finds an app by its address, and offers Make private and Take
  down (FR-092, FR-093).

- Lock and Unlock set the account's state on the hosting service, and
  deleting an account tears its apps down, each delivered by the worker
  until the hosting service confirms (FR-184, FR-185).

- The account service's hosting gate page names the abuse address when
  `HOSTING_ABUSE_ADDRESS` is set, and says nothing about it otherwise; the
  home page and the Terms add it once the address exists (FR-186).

- A gallery task can deploy a small app (Hosted apps). Leverage snapshots
  the work at Submit, builds an image after review, and deploys it only
  after the owner approves that exact image; the task page's Live app card
  shows its address, Share and Remove app. The hosting service has not
  been deployed yet.

- An app's page on the admin page offers Allow share after an admin's Make
  private, so its owner can share the app again; the change is recorded
  before it is sent (FR-093).

### Changed

- The API takes the hosting service's receipt public keys from
  `LEVERAGE_HOSTING_KEYS` in `.env`. Left empty, the server accepts no
  deploy receipt and warns when it starts (FR-178).

- The admin page offers Make private for every live app, shared or not.

- Hosted apps: while the server has no hosting receipt key in
  `LEVERAGE_HOSTING_KEYS`, Add task, Complete contract and Edit contract
  refuse Deploy a live app and say why (FR-170, FR-178).

- The Live app card offers Stop, not Waive, while a deploy waits for the
  owner's approval (FR-181).

- Share on, Share off and Remove app show as being made until the helper
  reports them; the log records them only then, and a change that fails
  opens Live app change failed in Needs you (FR-187).

- A shared static site is served from CloudFront's cache; a private app is
  never cached (HA-13, HA-15).

- An admin's Make private now holds every app of the account, new ones
  included, until an admin allows Share again (AD-7).

- The Privacy page says that the hosting service keeps its records of each
  app, its deploys and its name, with the account, workspace and task IDs,
  after the app is taken down and after the account is deleted.

### Fixed

- Hosted apps: the deploy request names the snapshot recorded with the
  image, so a deploy no longer stops with an invalid manifest (FR-177).

- Every push has a tag of its own, and the deploy receipt reaches the
  server exactly as the hosting service signed it (FR-177, FR-178).

- Building an app needs Docker Desktop's containerd image store. Without
  it, Build not possible says to turn it on in Docker Desktop's settings
  (FR-175).

- Remove app takes down what a deploy created when its receipt failed its
  check, and cancelling a task whose deploy started does the same, so no
  app is left online with nothing to remove it (FR-178, FR-180).

- A deploy receipt that arrives after Waive, or for an action already
  done, is refused and no longer holds the task (FR-178).

- Unlocking an account just after locking it no longer leaves its live apps
  shared: the hosting service now always learns of the Lock before the
  Unlock (FR-098, FR-184). The account service alarms when a Lock, Unlock or
  teardown for the hosting service has waited 30 minutes.

- A Share or Remove app the Mac never finishes now ends after two minutes in
  Live app change failed, so the Live app card no longer waits for good
  (FR-187).

- When taking down what a waived or cancelled deploy created fails, Live app
  change failed now offers Try again, and it closes once the app is down
  (FR-180, FR-187).

- The Live app card offers Share and Remove app exactly when the server
  accepts them (FR-181).

- The Privacy page now says that a deployed app's files go to the hosting
  service and that admins can open private apps.

- A Share on, Share off or Remove app that the hosting service makes after
  Leverage stopped waiting for it is now recorded, and its Live app change
  failed item closes, unless a newer change of the app was asked for since
  (FR-187).

### Security

- Hosted apps: only the helper the Leverage app launches gets the hosted
  session, over its standard input; the session's Keychain item names the
  app alone, and a public build has the hosting origin compiled in
  (FR-188).

- The work snapshot and the image leave out `.git`, `node_modules`, `.env`
  and `.env.*` and `.DS_Store` at any depth, and the deploy reads the app's
  manifest from the approved snapshot only, checked strictly (FR-174,
  FR-177).

- Hosted apps: a static site never serves a path with a segment that starts
  with `.`, such as `/.env` or `/.git/config`, and its files are unpacked
  without them; the work snapshot and the image leave out `.git/`, `.env`
  and `.env.*`, `node_modules/` and `.DS_Store` (FR-174).

- An admin's open of another account's app is recorded only after the
  admin confirms it on the account service's page, and a private app visit
  waits at most 5 minutes for sign-in (FR-103, FR-182).

- The account service answers `429` to an address whose hosting service
  calls keep failing the identity check, before it asks AWS again.

- The hosting service checks a hosting token's signature before it asks
  the account service anything, so a forged token costs no call (FR-188).

- A rate rule limits each address's requests to apps, and at the month's
  budget the apps and the control API stop until the owner restores them.

- A static site's image layers honour deleted files, so a file removed in
  a later layer is not published.

- The Mac sends the hosting service a hosting token that expires after 15
  minutes and ends with its session, never the hosted session itself
  (FR-188).

- An app's database at its 1 GB cap takes no new connection and its
  sessions end, and statements over 30 seconds are ended (HA-12).

- A static site is refused at deploy over 2,000 files, 100 MiB or 4 MB a
  file, and its image layers are unpacked by a function of their own.

- The hosting control API limits each address's calls and no longer holds
  the database administrator's access.

## [0.1.0-beta.2] - 2026-12-02

### Added

- Verified admins can manage hosted accounts, profile images, roles,
  subscriptions and the live apps per account setting from the browser
  (FR-087 to FR-091, FR-094 to FR-103).

- The owner can change an API token's spend ceiling per run on its
  Credentials row, and the app saves it on the server (FR-077).

- An OpenRouter API token carries out work through opencode, like the
  Claude, OpenAI, Gemini and Grok API tokens. OpenRouter counts as its own
  provider: the provider rule compares OpenRouter, not the vendor of the
  model its token runs (FR-075).

- Add credential asks, for an API token, which model it runs, from its
  provider's priced models that use tools, each with its price per million
  input and output tokens, and its spend ceiling per run, with $2.00
  offered (FR-077, FR-082).

- Needs you has a Token stopped working item, with Verify and Remove and
  never Sign in again, for a token that stops working during a run
  (FR-065).

- The Subscription page lists your receipts, newest first, each with its
  date, amount, plan and a View link to Stripe's invoice page. The next
  payment shows the amount Stripe will charge, with tax and any plan
  change included (FR-012, FR-013).

- Add credential checks that opencode is installed before it checks an API
  token whose provider carries out work, and offers to install it when it
  is missing, as it does a login's own tool. Verify of such a token says
  when opencode is missing.

- API tokens of the Claude API, the OpenAI API, the Gemini API and the
  Grok API carry out work: an agent can run on one, and work hands off to
  one, through opencode, which the owner installs (FR-071, ADR 0024). The
  commands a build runs can read the token, and the token's row says so.
  OpenRouter tokens are not used for work yet (FR-075).

- Let visitors request Leverage beta access from the marketing website.

- Draft Privacy and Terms pages and a private support contact placeholder
  on the Age of Lever site.

- When a newer Mac release is ready, Update App appears above the account
  menu. Signed installations can update in place. Source builds open the
  verified download.

- The Subscription page, opened from the account menu: with no
  subscription it offers Pro, Starter and Plus and opens Stripe Checkout
  in the browser, waits there with Open checkout again and Cancel, and
  says "You're on [plan]" by itself once the payment goes through. With a
  subscription it shows the plan, the next payment, the payment method
  and a failed payment's deadline, and opens Stripe's pages for Update,
  receipts, Change plan and Cancel subscription. The Needs you item's
  Update payment method and Open Subscription now work. The app reaches
  the subscription service with the hosted sign-in and never sees a card.

- The database now refuses a second login of a provider that allows one
  login per workspace (Gemini and Grok), as the provider's descriptor
  says. Upgrading stops, naming the logins to remove, if a workspace
  already holds two.

- The hosted account service has a subscription service for Stripe
  sandbox billing: Checkout for the Starter, Plus and Pro plans, Stripe's
  customer portal, the owner's subscription state, and signed Stripe
  events, including a failed payment due 14 days after the first failed
  attempt. It stays off until its Stripe keys and Prices are set.

- You can delete your Leverage account from your account page on the web or
  from Settings on the Mac, with your current password. Every browser and Mac
  is signed out at once and a confirmation email follows. The workspace stays
  on your Mac, locked to the deleted account.

- The account row shows the subscription's plan, "No subscription", or
  "Card declined" under the email, and its menu shows the plan with its
  price. A subscription payment that does not go through opens one
  Subscription item in Needs you, with a notification, and the item
  clears when the payment is made. The subscription's state stays on
  this Mac and out of the task log. Until the subscription service is
  connected, the app shows "No subscription".

- Deleting your Leverage account is refused while Stripe still charges its
  subscription, on the web and on the Mac, with a message to cancel the
  subscription first. A subscription already set to end does not stop the
  deletion, and the rest of its paid period is lost. Leverage then closes
  any open Stripe checkout and deletes its billing records with the account;
  Stripe keeps its own record of your payments.

### Changed

- When the Leverage team deletes an account from the admin page, the
  confirmation email says only that the account was deleted and can't be
  recovered (FR-099).

- An admin change to a hosted account's email sends a notice to the
  former address (FR-096).

- A deletion notice now says when the Leverage team deleted the account
  (FR-099).

- The last verified, unlocked admin cannot delete their own account.
  The account service returns `last_admin` (FR-086, FR-100).

- Sign-in, account deletion and admin pages use a same-origin referrer
  policy so their forms reach CSRF validation with a valid Origin
  (FR-086, FR-089).

- Pull requests record their changelog entry as a file of its own in
  `changelog.d/` instead of editing `CHANGELOG.md`, so parallel pull
  requests no longer conflict on it. `scripts/changelog.py` checks the
  files, shows the Unreleased section they make and folds them into
  `CHANGELOG.md` at a release.

- Change plan and Cancel subscription now take effect from the app's own
  sheets, without Stripe asking again in the browser. A plan change adds
  the difference to, or credits it on, the next payment; cancelling ends
  the subscription with the paid period, whose date the app also shows
  while a payment is due (FR-014, FR-015).

- An agent that cannot start says to check its login or token in
  Credentials, and the Handoff tab's last rule says the app asks to verify
  a token that stopped working.

- Only Grok Build's search folders and `PATH` hold `~/.grok/bin` now.
  Claude Code, Codex and Antigravity are no longer looked for there and
  no longer see it on their `PATH`.

### Fixed

- Sign-up, sign-out, password reset and email verification on the Leverage
  account website work in browsers. The pages sent no referrer, so
  browsers posted their forms with an empty origin, which the security
  check refused.

- Leverage account emails, such as the email that verifies a new
  account, reach their recipients. Amazon SES refused every message
  because the mail worker was not allowed to send raw email.

- Deleting your Leverage account from Settings on the Mac, while you are its
  only admin, now says why it was refused instead of a connection error
  (FR-100).

## [0.1.0-beta.1] - 2026-11-30

### Added

- File > Export Workspace… saves your projects, tasks and their results
  into a new private folder on your Mac, as a readable Markdown file and a
  versioned JSON file. It holds no passwords, tokens, sign-ins or deleted
  content, and the app says how to store it safely (FR-085).

- The Mac download uses one permanent URL across the website, GitHub README and app. Beta releases are verified on CAIO before promotion.

- All 32 Imaginarium prompts have individual cover images. The gallery
  reads prompts, descriptions and artwork from the local database, so
  catalog revisions can be published without rebuilding the Mac app.

- Public Mac builds check release status, offer an approved replacement for withdrawn builds, and verify a restorable backup before upgrading a workspace.

- Rules now let you keep work from going back to the agent that gave it up
  and let a builder's progress comment keep its task claimed. Two optional
  rules remind you when a task stays Ready after the app takes it back and
  let you set separate time limits for agents the app runs and agents that
  connect on their own.

- Shared Leverage signup for the website and Mac. Public builds bind each
  workspace to the owner’s verified account. The hosted account service
  supports email verification, password recovery and sign-out.

- Release packaging for an Apple Silicon disk image with the matching local
  API image bundled, and an anonymous check of the promoted download.

- Task pages open to Comments, where you can read and add comments and
  answer questions waiting for you. Agents can read and add task comments.

- `scripts/check_home_paths.py` fails CI when a tracked file names a real
  user's home folder. The eval results check also looks for home paths
  and for more provider key shapes.

- CI runs the subscription preview's tests on every pull request.

- Dependabot proposes weekly updates for the API's gems, the Ruby image
  (patch versions only) and the PostgreSQL image (no new major version).

- [docs/DEPLOY.md](docs/DEPLOY.md#updating-the-model-list) describes how
  to update the model list.

- An offline subscription preview, a page to open in a browser
  ([docs/subscription/README.md](docs/subscription/README.md#interactive-preview)),
  exercises plan selection, checkout, billing changes and payment recovery
  with sample data. The app has no Subscription page yet, and its
  Subscription menu entry stays disabled.

- The sidebar account row shows the owner's sign-in email and opens a
  menu with Settings and Sign out.

- The Age of Lever page and the README say that Codex, Grok, Claude and
  Gemini belong to their respective owners and that Leverage is not
  affiliated with or endorsed by them.

- [docs/DEPLOY.md](docs/DEPLOY.md#the-first-run) and the README tell a
  person to read the providers' terms before adding a login, since a
  provider may not allow its tool to be driven by another app or work to
  move between two logins, and link the
  [provider terms record](docs/research/provider-terms/README.md).

- Every workspace has an Imaginarium project for gallery tasks. A new
  installation gets it at setup, and an
  existing one gets it once when the updated app starts its server. The
  side pane lists it first among the projects, on a faint rainbow tint.

- The Imaginarium tab offers 32 prompts that can be personalized, edited,
  copied, sent to Ready or saved to Ideas with their acceptance criteria.
  Tasks made from the gallery carry an Imaginarium badge.

- A new installation opens the setup assistant: a welcome, two logins
  from two providers, a General agent for each login, and a first task
  from three built-in starter tasks or one the owner writes. Leaving it
  with "Set up later" opens the task board with the setup checklist:
  four steps that tick when they are true, setup progress in the side
  pane, and a spotlight that dims the window and leaves the next control
  lit. The requirements and pictures are in
  [docs/onboarding/PRD.md](docs/onboarding/PRD.md).

- Added the Age of Lever marketing page with a provider-neutral board, a
  handoff example, and an interactive preview of the Imaginarium.

- Connect defaults to General. A General agent can build, review, draft
  contracts, check tasks, answer questions and decide approvals, one job,
  task or review at a time. A running seat the app manages restarts when
  its role changes to or from General. A General seat can build and do
  jobs on a Gemini login. Its review work passes over Gemini logins.
  The board shows task-specific reviewer availability and includes eligible
  General seats in account waits. A Ready task still shows the builder's
  login wait when a General seat with a free login lacks standing to build it.
  General build and review briefings include the instructions for that work.

- Prompt connections use one landing prompt with the seat's token and
  instructions to fetch `GET /v1/join` for HTTP or MCP. Prompt agents
  report their model and effort to the roster. To issue another landing
  prompt, remove the seat and connect a new one. Remove ends the seat's
  token and gives back its work.

- Connect and Change let the owner set Work on tasks, Deliver tasks and
  Create tasks. Turning Deliver tasks off returns held Working tasks to
  Ready. A Prompt agent with Create tasks can add a task with criteria
  and put it through the same checks as an owner's task. The task log and
  Activity name the agent that added it.

- Added the Credentials screen with limits and resets where available, API
  tokens, Refresh and Verify all, renaming and removing a credential, and
  reordering the handoff order. A usage reading can resume a waiting task
  as soon as a candidate has capacity. Needs you explains when Verify is
  needed. Pending local credential cleanup resumes when the helper starts.

- Worker questions and access requests, with owner replies and grants
  in Needs you.

- Outward actions after review, with approval or stop decisions, a
  Finishing lease for the original builder and owner choices for
  unconfirmed actions.

- Decided for you records approvals and answers made by deciding.
  Activity shows the workspace's events.

- Projects have briefs, budgets and pause controls. Tasks have project,
  priority and spending limit controls. Repeated failed reviews can
  require a stronger builder.

- Workspace settings and content deletion for finished work.

- The bundled MCP server exposes the agent interface for seats that
  connect on their own. All seven shipped rules act, and outward action
  approvals have their own eval suite.

- Completing a task withdraws its unanswered question jobs. An
  outstanding Approval item is answered before the action can be waived.
  Content deletion clears stored check reasons and evidence and resolves
  open Needs you items for unanswered questions. The spending fields
  share the Mac’s decimal separator and reject out-of-range amounts.

- Added rule checks: rules with versions in Settings, checks by an
  orchestrator agent, tasks that wait on a check, letting a check through
  once, a Timing section and rule checklist on each task, drafting a
  task's details, and the item that says no agent may review. The PRD's
  Rule checks milestone: every workspace has the seven shipped rules, on,
  written at sign-up or, for an existing installation, when the server
  starts. Four first act in the Questions and approvals milestone. The owner's rules
  gate a task becoming ready, an agent starting it, its work being
  submitted and its review passing; a rule Leverage checks itself answers
  at once, and one a model judges is a job for an orchestrator agent,
  which the helper starts like any other agent, while the task waits and
  goes on by itself when the check ends. A check that cannot run, an agent
  turned away by every check, a fourth try and an offline orchestrator
  each come to Needs you, and the owner can run a check again or let it
  through once with a reason. The provider rule keeps a reviewer off any
  provider that built the task, also after a handoff, and "No agent may
  review this" says when nobody may. The Rules screen in Settings edits,
  adds, reverts, turns off and removes rules, each change a new wording
  that earlier checks keep. The task page shows where a task's time went
  and what each rule said; a planner agent can draft a task's details. An
  agent's briefing and the reference runner's prompts carry the rules, and
  a rule's reason reaches a builder only as quoted material. The rule
  "Every task needs specific details" has its wording and an eval suite of
  24 cases, which Claude Code, Codex and Antigravity each passed at their
  default model at the time. On the current cases Codex and Antigravity
  pass, and Claude Code has not been run. The server's request log now
  keeps no text but ids. The PRD gains the changes S-1 to S-14; the
  choices are recorded in ADRs 0011 to 0013. After an adversarial review
  of the milestone: a waiting submit
  or pass completes when its rule is turned off, removed or saved; the
  re-run limit holds across a release; a check that cannot run while the
  orchestrator is online always opens its item, at once, beside another
  running check; turning a rule on again holds a task every agent was
  turned away from; cancelling a task withdraws all its checks and jobs; a
  waiting claim lapses for an agent that may no longer claim; a "note it"
  rule's check judges what the request held; task text has length limits;
  a checker's prompt breaks markers planted in task text; a builder sent
  back by a rule's check reads the rule and its reason; an agent that
  claims jobs is told to check for work every minute; a press after a
  refusal sends a new request; and the Needs you and Timing wording is
  plainer.

- Added handoff: work continues on the next account when one reaches its
  limit or is signed out, Needs you with notifications, the Handoff tab,
  pausing and editing tasks and agents, and a daily backup. The PRD's
  Handoff milestone: the reference runner recognises a limit or a sign-out
  in a provider tool's failed run, the helper reports it, and the server
  continues the task or review on the next account in the Handoff order,
  or holds the task until an account is available or the owner signs in
  again; the record names the account of every claim, review and switch,
  and each interruption's recovery time is in the task's log. Needs you
  lists what waits for the owner, with Sign in again, and the Mac app
  announces each item once in a macOS notification. The Handoff tab shows
  the order and its eight fixed rules. The owner can save a task as an
  idea and move it to Backlog, change a task's contract, pause and continue
  a task, and pause, resume and change an agent. A `backup` container dumps
  the database once a day to a folder on the Mac and keeps 14 (none while
  the database holds no workspace), and `bin/restore` makes the database
  again beside the old one and replaces it only once the restored log
  passes the replay test. The task page names the account a task waits
  for, as its card does. Signing out of the app and quickly back in starts
  the helper again, and a helper whose app is gone stops. Every
  interruption is shown with stand-in tools only, and the limit replies
  they play are made, not observed. The PRD gains the changes R-1 to R-10;
  the choices are recorded in ADRs 0008 to 0010.

- Added the core loop: sign-in, logins, agents the app runs, tasks from a
  form to Done. The PRD's Core loop milestone: `Leverage.app` starts the
  server and its timer sweep in Docker containers on the owner's Mac,
  creates the owner's sign-in, adds and verifies logins through the helper
  (installing a provider's tool where Leverage can), connects a builder and
  a reviewer, which the helper runs with the reference runner on those
  logins, and takes a task from the Add task form through review to Done,
  with every step in the event log and on the task page. A seat that
  connects on its own gets its token once and a landing prompt to paste
  into it. Every change goes through one transition function with
  idempotency keys, leases and timers. The PRD gains the changes Q-1 to
  Q-15; the choices are recorded in ADRs 0004 to 0007.

- The contract, the PRD's Contract milestone: `api/contract/` holds the
  fixed lists and event payload schemas, the state, step, hook, job, role,
  timer and Needs you tables, the shipped rules, the credential readers,
  the agent, owner and helper interfaces in OpenAPI 3.1, and eight golden
  traces; `api/db/` holds the migrations for every table of the Data model,
  with an append-only event log and a task state that changes only with an
  event; `Leverage::Gating` is the gating interface, with a stand-in and a
  conformance suite, including the re-entry of an outward action's gates.
  Two checks compare the PRD's tables with the contract in CI. The PRD gains the eleven changes the contract needed. The format
  is recorded in `docs/adr/0003-contract-format.md`.

- The skeleton of the build: a Rails API in `api/` that answers
  `GET /v1/health` and turns every unhandled error into one JSON shape; a Swift
  package in `mac/` with the library LeverageKit, the helper
  LeverageHelper and a one-window Mac app; `compose.yaml` to run the API and
  PostgreSQL in Docker containers on the owner's Mac; and a CI workflow that
  runs both test suites, RuboCop and the import check. The pinned
  versions and test tools are recorded in
  `docs/adr/0002-pinned-versions-test-tools-and-code-units.md`.

- Architecture rules AR-005, AR-006 and AR-007 are active: the components
  and their allowed dependency directions with an import check
  (`scripts/check_imports.py`), one mechanism per cross-cutting concern, and
  a check that a change to product source comes with a test.

- `docs/DEPLOY.md` describes how to configure, start, check and stop the
  skeleton on the owner's Mac.

- Repository scaffolding: README, MIT license, AUTHORS, contribution guide,
  code of conduct, security policy, and issue and pull request templates.

- Product requirements document structure in `docs/PRD.md` (requirements to
  follow).

- The PRD settles the gate before the contract: the owner's decisions on
  the stack, logins, handoff and notifications, 32 of the review's 89
  findings, the interrupted run as a release criterion, and a reordered
  build with handoff as its own milestone.

- Architecture and deployment document structure in `docs/`.

- `AGENTS.md` with instructions for AI coding agents.

- A progress file for the build (`docs/IMPLEMENTATION.md`), engineering
  practices in the architecture document with test-driven development first,
  and a rule in `CONTRIBUTING.md` for a run the maintainer delegates to an
  agent.

- The design reference: a working mockup of the app with a left pane, a
  project list, a Handoff tab and an app icon (`docs/design/`).

- `MAINTENANCE.md`: what to expect from the maintainer, and the project's
  scope limits.

- An AI-assisted contributions policy in `CONTRIBUTING.md`, a matching
  disclosure section in the pull request template, and a rule for AI-assisted
  vulnerability reports in `SECURITY.md`.

- Automated checks on every pull request: Markdown lint, internal links, PRD
  requirement IDs, and pull request title format. External links are checked
  weekly.

- Dependabot updates for the pinned GitHub Actions.

- A record of what four providers' published documents say about driving
  their subscription tools from another app, rotating accounts at a usage
  limit, and other software handling a login
  (`docs/research/provider-terms/`).

- A ruleset on `main`: changes land through pull requests with passing
  checks; force pushes and deletion are blocked.

- Research report on open source repository practices, with its notes and
  survey data, in `docs/research/open-source-practices/`.

- Architecture rules in `docs/ARCHITECTURE.md`: four active now and three
  that wait for code. A pull request answers the active rules in its
  description (Dependabot is exempt from that part), and a new required
  "Rules compliance" check verifies the answers.

- A `check-rules` skill for agents in `.agents/skills/`, linked from
  `.claude/skills/`.

- The version 1 product requirements in `docs/PRD.md` (a draft), with the
  record of its adversarial review in `docs/research/prd-review/`.

- The first architecture decision record: a Rails API with PostgreSQL,
  shipped in Docker containers that run on the owner's Mac for the first run
  and later on a server the owner controls; a native Swift and SwiftUI Mac
  app as a thin client; and a Swift helper on the owner's Mac that runs the
  providers' tools (`docs/adr/0001-rails-api-postgresql-and-a-mac-client.md`).

### Changed

- An agent that adds a task no longer takes that task's checks at "before
  a task is ready", whatever its role, also after the owner completes the
  task's contract. With one agent able to check, a task that agent adds
  ends its check in error, and with a General agent "Orchestrator
  offline" opens, where the agent used to pass its own task.

- An agent the owner has turned off can no longer send the result of a
  job it holds or add tasks: both are refused `forbidden`, and its join
  instructions say it is off. Its job goes to another agent, or to the
  owner, when the job's time runs out. A paused agent still finishes its
  job and can still add tasks.

- A planner's contract draft can no longer add, replace or remove a
  task's outward actions. The server keeps the saved actions, as it keeps
  the work reference, minimum strength and budget cap.

- The content of the Imaginarium project can no longer be deleted, in the
  server or the app, because nothing makes another one and the gallery
  needs it. The content of its Done and Cancelled tasks can still be
  deleted.

- Every `task.created` event is written in one shape, payload version 2,
  with `imaginarium_entry` and `added_criterion_ids`. Version 1 is kept for
  logs that already hold it.

- One cost report, review verdict or job result carries at most 100,000
  US dollars of spend, and a larger one is `422 invalid`, so one mistaken
  report can no longer fill a project's total and block every later
  report with a cost in that project.

- A question, its assumption, an access request, the owner's answer, a
  project's name and goal and a brief entry have length limits, and a
  brief has at most 100 entries; a longer one is `422 invalid`. A request
  body over 4 MiB is refused `400 malformed` before it is read.

- A build, a review or an outward action whose prompt is over 512 KiB
  starts no tool, logs the sizes and counts as a failed tool run.

- Copy in Connect keeps the landing prompt on this Mac's clipboard (no
  Universal Clipboard) and marks it so that clipboard-history tools that
  honour the mark skip it.

- Each container's log is capped at three files of 10 MB.

- `.env.example` and DEPLOY.md say that `SECRET_KEY_BASE` is needed for
  Rails to start and signs none of Leverage's tokens. The contract says
  that the server stores the model Add credential sends and fills in no
  default.

- `scripts/check_model_catalog.py` rejects a `checked_on` that is not a
  calendar date, a documented source that is not an `https` address, and
  a help or probe file that does not name the model id or default it
  evidences as a whole id.

- `scripts/restore_drill.sh --from-project` takes only an end-to-end run's
  `leverage-e2e-` project, and `scripts/speed_run.sh` always runs in a
  compose project of its own, so neither can remove the database of the
  owner's, the app's or another exported stack.

- The local Markdown lint command is pinned to markdownlint-cli2 0.24.2,
  the version CI runs. CONTRIBUTING.md names the code checks every pull
  request runs and points to their commands in AGENTS.md.

- The subscription preview keeps Change plan and Cancel subscription
  while a payment is due.

- The Age of Lever page and the README say that Leverage is built to keep
  work moving at a limit or a sign-out and that this has been shown so far
  only with stand-in tools, with a link to
  [how far it is proven](docs/IMPLEMENTATION.md#what-the-handoff-milestone-proves-and-how-far).
  The page's Handoff example is labelled Illustration.

- The API depends on the seven parts of Rails it uses (`railties`,
  `activesupport`, `activemodel`, `activerecord`, `activejob`, `actionpack`
  and `actionview`) instead of the `rails` gem. Its image no longer
  installs Action Mailer, Action Mailbox, Action Text, Active Storage,
  Action Cable or the gems only they need.

- The README describes how Leverage coordinates AI agents on the Mac and
  keeps tasks moving through provider interruptions.

- The left pane's Rules tab holds rules and workspace settings. Leverage
  Settings (⌘ ,) offers Same as this Mac, Light and Dark. Provider login
  rows are labeled Login.

- Add task and Edit contract use details in place of a separate task goal.
  The upgrade folds existing task goals into their details and updates an
  untouched "Every task needs specific details" rule to use the new wording.

- Add task can fill in where the work is from the project's latest usable
  work reference. Paste link and Choose folder on this Mac are available
  when no project is selected or the work-reference field is empty.

- Needs you offers Open System Settings when notifications are off.

- Native Connect offers Add a login when there are no logins. Native
  Connect and Change offer model and supported effort choices from the
  shared catalog, with the tool's default first. Prompt can connect
  without a login or model choice.

- Settings groups the list into Orchestrator rules and Other agent rules.

- The Agent roster marks task checking as untested until the eval suites
  pass on the updated task contract.

- The Age of Lever page puts the Handoff demo before the Imaginarium and
  keeps its navigation visible while scrolling.

- The Board tab is named Task board.

- Pull requests are welcome at any time; opening an issue first is optional.

- The product is written "Leverage", with a capital L, in the documents and
  in the app's words.

### Fixed

- Leverage starts an agent again if its run stops with an error. If it
  stops repeatedly, Needs you names the agent and offers Start and Open
  Agents. The roster shows when a Prompt agent has yet to connect or was
  last seen, and when an agent Leverage runs is waiting for a restart.
  Completed work in the current run or choosing Start gives the agent a
  fresh restart budget.

- Upgrading to the public Mac app can link an existing workspace with the
  earlier local password. Repeated wrong passwords trigger a wait for
  that hosted account. Additional accounts share a wait when the workspace
  retry pool is full. The app tells the owner when they can try again.
  A valid Leverage account can reopen the workspace after the offline
  allowance ends without asking for the account password again.

- Hosted registration, sign-in and recovery have client-specific limits.
  Active native sessions have a sliding expiry.

- Network failures preserve offline access within its original allowance.
  A valid lease survives clock rollback, sleep and Docker VM restart.
  A forward clock step can expire it early. Online sign-in restores
  access without requiring sign-out first. Agents retry interrupted
  commands with their original keys. Sign-out deletes the device session
  even when the clocks disagree. Pending agent restarts keep their deadline
  and retry budget while the workspace is locked.

- When an app-run builder's tool says it cannot finish a criterion, the
  builder asks a blocking question with the tool's reason. If the
  question reaches the owner, it appears in Needs you and the task
  stays in Blocked until the owner answers. The builder then retries
  the work with the answer. The same applies to rework after a rule
  check refuses a submission.

- When the owner completes the contract of a task an agent added, or a
  planner drafts it at the owner's request, the task log records that
  choice instead of "That no longer needs you."

- An agent with Work on tasks off is still offered the job it already
  holds, and can pick it up again after its run moves to another account.
  Its join instructions list `submit_task` when Deliver tasks is on.

- A task saved to Ideas from the Imaginarium, promoted and sent records
  its build steps per criterion and its review step against the review
  criterion. The steps already stored for such a task are rebuilt from the
  log once, when the updated server first starts, and `bin/restore` makes
  the same repair in a dump made before it, so `leverage:verify_log` and a
  restore pass again.

- A General agent whose lease on one task had lapsed, while another task
  it built waited in Finishing, no longer makes every other command in the
  workspace fail with a server error.

- `leverage:verify_log` and `bin/restore` no longer report a New prompt
  logged before App round 2 that ended a waiting command whose check was
  held at the re-run limit.

- The log audit reads a New prompt logged before App round 2 only for that
  seat's own work: the task it built, the reviews it held, its own waiting
  commands and the Finishing tasks it built. A release, withdrawn check or
  hold of another seat's work under that command is now reported, as is a
  sweep that writes anything other than closing the "Agents have added 50
  open tasks" item.

- `bin/restore` brings a dump made by an earlier version to the current
  schema before the replay test, so dumps kept from before an upgrade
  restore with the documented command. A dump made by a later version is
  refused with a message that says so. Every restored event gets the
  transaction id 0, so that in a new cluster no restored event can stand
  in for one a later transaction never wrote.

- A NUL character in a request is refused `422 invalid`, or `404` in a
  command key, instead of causing a server error.

- An app-run agent no longer claims and gives back the same task or review
  without end. After giving work back it waits a second before asking
  again, and three give-backs in a row (a work reference that names no
  folder on this Mac, a tool that says it cannot do the work, a failed
  run) stop the agent with an error.

- A Codex run that reconnected and then succeeded is no longer thrown away
  as a failed run, and its tokens are reported.

- A number out of range in a provider tool's output (a usage figure, or
  Codex's reset time) no longer crashes the runner. A limit with an
  unreadable reset time is reported with no reset time.

- When the server does not take the result of an Add credential, the
  helper removes the token or sign-in that Add saved, so nothing stays on
  the Mac for a credential that is never listed.

- The Imaginarium gallery's search also finds prompts by their category
  name, as each tile's chip shows it.

- Each Make it yours field in Try it shows its label above it, also while
  it holds its default.

- Connect's Done waits until the landing prompt has arrived, so closing
  the sheet can no longer lose the only prompt with the seat's token.

- The chosen appearance, Light or Dark, also applies to panels such as
  Choose folder, and Same as this Mac follows the Mac again.

- An app started with another `LEVERAGE_SUPPORT_DIR` gets its own compose
  project and Keychain session, instead of taking over the owner's server
  or signing the owner out. A folder used that way before keeps its data
  under the project `leverage-app`, which `LEVERAGE_COMPOSE_PROJECT`
  reaches.

- Why the server did not start is kept in `logs/app.log` in the support
  folder, and the start-up screen says where it is. A problem with the
  app's own folder no longer tells the owner to check Docker Desktop.

- When the support folder's `server/.env` is lost but the database is
  still in Docker, the app writes no new passwords and explains how to get
  the database back.

- The eval results no longer record why a provider's account refused a
  run, and the eval check refuses a not-run reason that names account or
  billing state.

- The eval check holds specific-details results to their ledger's latest
  settled run and tool-run counts, as it already did for the approvals
  suite.

- General-mode eval results and ledger entries record the General job
  rules they ran with (`job_rules_sha256`), so changing those rules
  without running the suites again fails CI.

- Log verification recognizes a credential switch when an action
  approved by a check override grants the builder a fresh lease.

- `bin/rails leverage:verify_log` passes again for a workspace created
  before the Imaginarium project. Its sign-up wrote only the shipped
  rules, and the check now reads it that way.

- A planner's empty draft keeps the task's saved details, including goal
  text folded on upgrade.

- Add task refreshes project work references after task changes, builder
  submissions and content deletion. Paste link explains when the
  clipboard has no supported link or folder path.

- Native Connect lets the owner retry a failed login read.

- The server waits for PostgreSQL to accept TCP connections before
  starting, including when it starts with a new database after a restore.

- Log verification recognizes rule checks the orchestrator retries before
  the workspace's offline item opens.

- Saving an unchanged seat leaves reviewer eligibility updates to the
  timer sweep.

### Security

- The API answers only requests addressed to `127.0.0.1`, `localhost` or
  `[::1]`. The compose service name `api` is no longer an allowed host, so
  a network that controls name resolution cannot point a page at the
  server.

- Owner sign-in counts wrong passwords: after ten inside a minute, sign-in
  is refused for a minute, with the right password too. A session that is
  already open keeps working.

- A seat and the helper each hold one waiting long poll. A newer one ends
  the older, so one agent cannot occupy every thread of the server.

- The landing prompt and the HTTP join instructions tell a
  prompt-connected agent to keep its token in a file only it can read and
  send the header from that file, never on a command line, where other
  accounts on the Mac could read it.

- `.env.example` no longer carries working secrets: its database passwords
  and `SECRET_KEY_BASE` are empty. `python3 -I scripts/make_env.py`
  replaces `cp .env.example .env`: it writes a `.env` with random values of
  its own and never touches an existing one. compose refuses to start
  while `POSTGRES_PASSWORD` or `SECRET_KEY_BASE` is empty. A `.env` copied
  from an earlier example still holds its published `change-me` values
  and runs on them until they are replaced; PostgreSQL keeps the password
  its volume was first made with.

- The application's database role can only read Rails' `schema_migrations`
  and `ar_internal_metadata`; only the owner role's migrations write them.

- `api/Dockerfile` no longer pulls a build frontend image by a floating
  tag. Every image the build pulls is named with a digest, the Ruby
  image's tag is written out instead of taken from `ARG RUBY_VERSION`,
  and a self-test holds both.

- Database dumps and exported keychains are git-ignored by name wherever
  they are written in the checkout.

- The app, the helper, the runner and the MCP server no longer keep a URL
  cache. Earlier builds wrote the API's answers and their bearer tokens,
  the owner's session among them, to plain files under `~/Library/Caches`.
  Each program now removes its own cache files when it starts. If you ran
  an earlier build, sign out and in once, and remove and connect again
  any agent that connected on its own.

- A task's "Where the work is" can no longer point a tool at the Mac's
  root, the home folder itself, Leverage's own support folder, or
  `~/Library` outside cloud drive folders. A link to one of these is
  refused too, and such a task is given back like one whose folder does
  not exist.

- The work folder's path is no longer part of a builder's or reviewer's
  prompt, so a folder's name cannot add instructions to it.
