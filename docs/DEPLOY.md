# Deployment

| | |
|---|---|
| **Status** | One environment on the owner's Mac. The public app runs the server natively, without Docker; a source build starts its containers. Nine of the eleven shipped rules are on by default. Credentials can add, check and manage API tokens. |
| **Last updated** | 2026-12-05 |

This document says how to run and operate Leverage: how to stand it up from
scratch, check that it works, stop it, and what is not decided yet. It is
written so that someone who has never run Leverage can follow it without
help.

Leverage runs on the owner's Mac. The Mac app, `Leverage.app`, starts the
server (the API, its timer sweep, its daily backup and PostgreSQL), and
after the owner signs in it starts the helper, which runs the agents on
the owner's logins. The public download runs the server natively, with the
signed Ruby, Rails and PostgreSQL inside the app, and needs no Docker
([ADR 0032](adr/0032-evaluate-an-app-managed-linux-runtime.md)). A source
build made with `scripts/build_app.sh` runs it in Docker containers. How the parts are packaged is
[ADR 0004](adr/0004-one-app-bundle-for-the-first-run.md). Every command
below was run on an Apple silicon Mac with the pinned versions in
[ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md), unless it
says otherwise.

## Marketing page

[Age of Lever](https://ageoflever.com/) serves the static files in
`marketing-page/`. The `Deploy Age of Lever` workflow checks that the `CI`
and `Docs checks` push runs passed for the same `main` commit before it
publishes. It publishes only when the site's Git tree differs from the last
successful deployment or an interrupted deployment needs repair.

The workflow assumes the `AgeOfLeverGitHubDeploy` IAM role through GitHub
OIDC. Its trust is limited to this repository's immutable `main` subject and
the `Deploy Age of Lever` workflow. The role can manage files in the
`ageoflever-web-sitebucket-wymjk9jfrnqo` bucket and create and check invalidations
on distribution `E2753A9QFGUJ6U`. Long-lived credentials are unnecessary.

GitHub Actions serializes deployments. The publisher uploads assets before
the index, removes retired files, waits for CloudFront invalidation, and
compares the home, Help, Privacy and Terms pages on both public HTTPS
hostnames with the files in the checkout. It then records the published Git
tree in `.well-known/deployed-marketing-revision`.

To retry an interrupted deployment, run **Deploy Age of Lever** from the
GitHub Actions tab on `main`. A retry still requires successful `CI` and
`Docs checks` push runs for the current `main` commit. Revert a site change
through a pull request to publish the previous contents.

## Prerequisites

- To use the public download: a Mac with Apple silicon and macOS 14 or
  later. It needs no Docker, and no Ruby or PostgreSQL of the Mac's own.
- To use a source build: a Mac with macOS 14 or later and Docker Desktop
  installed. The app starts Docker Desktop when it is not running, and says
  so when it is not installed. Ruby is never needed on the Mac.
- To build the app, also: Xcode 26 or later (Swift 6.2 or later; check with
  `swift --version`), Docker Desktop running, and a clone of this
  repository. Building needs the network once, for the images.

## Building the app

From the repository root, on the Mac the app will run on:

```bash
scripts/build_app.sh
```

It builds the API image in this Mac's Docker under a new tag, which it
writes into the bundle's `Info.plist` as `LeverageAPIImageTag`:
`source-r<revision>-<commit>-<random>` for a clean mainline commit,
`source-<commit>-<random>` for another clean commit (each with the first 12
digits of the commit), and `source-<commit>-dirty-<random>` for a tree with
changes. The random part is new for every build, so no build, not even a
rebuild of the same commit, moves the tag an earlier bundle starts.
`API_IMAGE_TAG` names another tag. Builds made before this rule used
`leverage-api:<version>`, or `source-<commit>` without the random part for
a clean commit. Each build adds an image, which `docker image rm` removes
once no installation uses it. The script also pulls the PostgreSQL image
`compose.yaml` pins by its digest, builds the app, the helper, the runner
and the MCP server in release mode, and writes `dist/Leverage.app`, signed
ad hoc and not notarized, so it runs on this Mac only.

`scripts/build_app.sh --no-image` builds the bundle without the image. It
names the image the last full build of this checkout made, which that
build records in `dist/.api-image.json`, as long as nothing under `api/`
has changed since; otherwise it stops and says so, unless `API_IMAGE_TAG`
names an image (CI names one that is never started). The bundle is meant to be moved anywhere and opened from Finder; so
far it has been opened only by `scripts/smoke_app.sh`, with a Finder-like
environment.

## Selecting a release commit

Except for Mac betas, release commands require successful
`CI` and `Docs checks` push runs on `yuric/leverage`'s `main` for the
full source SHA. To check a candidate revision, run
`python3 -I scripts/require_main_ci.py <commit>`. Each merge keeps its
own runs, so later merges can proceed while the candidate finishes.
PR checks and manual CI runs can be used to test work before merge.

Mac betas run independently of both workflow results. The tag must be
`v<version>-beta.<positive number>` and resolve to the exact source on
the first-parent history of `main`. Keep a full checkout with a current
`origin/main`. To verify a tagged Mac source, run
`python3 -I scripts/require_main_ci.py --mac-tag <tag> <commit>`.
Stable Mac releases still require both successful push runs. A beta
checkpoint from before this change runs its original release scripts,
including their CI checks. Resume it with those scripts to preserve the
installer and its verification records.

The marketing publisher uploads the selected Git tree. The beta publisher
checks the live download controls on both hosts against the deployed
marketing tree from `main`, even when a later website change is pending.
The Mac release
checks the tag, notarization receipt and installer checksum at promotion.
The [accounts runbook](../infra/accounts/README.md) ties the checked
commit to its ECR digest at migration and service rollout.
The [hosting service runbook](../infra/hosted-apps/README.md) prepares
the service change set with the artifact version built from its checked
commit.

## Mac interaction recording

For FR-225, publish the [privacy notice](../marketing-page/privacy.html)
before distributing the Mac build. The build includes the Leverage
project's publishable upload key. Confirm the key matches the project in
the [MacInteractionKit dashboard](https://macinteractionkit.ageoflever.com/).
Deploy a collector that accepts schema 1 `layout` events before distributing
the visual replay build.

Check the collector's [ingestion readiness](https://macinteractionkit.ageoflever.com/ready/)
before recording. HTTP 503 means uploads must wait for storage capacity.
The dashboard and liveness check can still succeed during that pause.
Keep the app open while delivery recovers. Test forced failures only
against an isolated collector.

1. Sign in to a hosted test account on a Mac with no saved recording
   preferences for that account. Confirm that recording starts, the toolbar
   shows the recording indicator and stop control, and Settings shows both
   recording and pointer movement enabled.
2. Click a tagged control, submit a task, and move the pointer in an eligible
   tab. Leave the window active and focused on that tab long enough for a
   timing checkpoint, then switch to another eligible tab. Background the
   app, return to it, and leave the tab. Wait for the batches to arrive.
3. Open the Leverage project in the dashboard. Check the click count, task
   outcome, the control layout and pointer paths in replay, and timing from
   the checkpoint and tab changes. Confirm that timing excludes the interval
   when the window was in the background.
4. Turn off pointer movement in Settings and confirm that layouts and clicks
   still arrive without pointer paths. Stop recording from the toolbar and
   confirm that further activity creates no new recordings or events.
   Relaunch and confirm recording stays off. Repeat the upgrade check with
   a saved opt-out from the earlier account-service build.
5. Remove the test recordings from the dashboard. Hosted recordings expire
   after 14 days independently of Leverage account deletion.

Earlier builds that require an opt-in continue to require it. Keep the
account service's cleanup worker running for
[older Mac builds and their retained events](../accounts/README.md#mac-interaction-analytics).
Keep any trace exports private and delete them after use.

## Shared account infrastructure

The [hosted Rails account service](../accounts/README.md) owns the Leverage account database.
Its [production runbook](../infra/accounts/README.md) covers credentials,
rollout, mail, billing, backups and recovery.
The service stack's [alarms](../infra/accounts/README.md#alarms) email the
operator's `AlarmEmail` when the site answers 5xx, has no healthy web task,
runs fewer tasks than desired, the mail worker stops reporting or account
mail keeps failing. The [gateway rollout](../infra/accounts/README.md#gateway-rollout)
moves the account hostname to CloudFront. Both routes redirect HTTP GET
and HEAD to HTTPS with 301. CloudFront returns 307 for HTTP/1.1 writes
and rejects their older HTTP equivalents. Clients must send credentials
and Stripe deliveries directly over HTTPS.
The web and refund worker tasks receive the Stripe API key from Secrets
Manager. Only the web task receives the webhook signing secret
(see [Billing](../infra/accounts/README.md#billing)). Billing stays off until
both secrets and the three Price ids are set.
Profile images are held in the retained S3 bucket described in
[ADR 0026](adr/0026-store-profile-images-on-s3-with-active-storage.md).
Follow the [account service runbook](../infra/accounts/README.md) to
provision the bucket and web role, migrate the database and promote the
first admin. An operator with a verified browser session opens `/admin`.
Both marketing hostnames link to the same HTTPS signup form. Web sessions
use host-only cookies. The Mac app uses a separately revocable bearer token.
The workspace API and its database run locally on each Mac. See
[ADR 0020](adr/0020-hosted-leverage-accounts.md) and the
[first public release requirements](first-public-release.md).

### Hosted apps

Deploy a live app (FR-170 to FR-188) needs two settings that exist only
once the [hosting service](../infra/hosted-apps/README.md) is deployed:

- the hosting service's origin (`LEVERAGE_HOSTING_URL`), compiled into
  public Mac builds, which the helper and the app call;
- the hosting service's receipt public keys in the API's environment,
  `LEVERAGE_HOSTING_KEYS`: a JSON object of key ID to PEM public key, on
  one line in `.env`, which `compose.yaml` passes to the API (FR-178).

The hosting service was deployed on 4 December 2026. Its origin, the
service stack's `ControlUrl` (a Lambda function URL, as there is no
control host alias yet), is `HostedEndpoints.publicHostingOrigin`
(`mac/Sources/LeverageKit/HostedEndpoints.swift`), so a public build
reaches it. The API reads the receipt keys only from
`LEVERAGE_HOSTING_KEYS`. A public build compiles in the keys the control
API's `GET /v1/keys` gave once the verification deployment's checks passed
(5 December 2026), `HostedEndpoints.publicReceiptKeys`, and the app writes
them to the server's generated `.env` on every start
(`ServerFiles.prepare`), so they follow the bundle like the image tag. A
receipt key rotation that retires a key therefore needs a new build before
the old key stops signing. A source build leaves the variable to the
developer.
The private managed installer, when packaged with its bundled image
builder and crane, requires the verified public keys and puts them on its
signed guest media ([packaging and key rotation](../scripts/runtime-prototype/candidate/README.md#package-on-the-development-mac)). With it empty, its default, the server accepts no deploy
receipt and logs a warning naming the variable when it starts. With no
usable key the API refuses to add Deploy a live app to a task (FR-170):
`HostedApps.check_actions!` raises `NO_RECEIPT_KEY` when
`DeployReceipts.usable_key?` is false.

An API from the same build as the app is the supported pair. A newer
API refuses an owner's command on Deploy a live app that names neither
the Live app card it was chosen on nor a Needs you item (FR-181):
`invalid_state`, with a `reason` that says to update the app, and nothing
is queued. It also refuses an Approve or Stop that does not name the
image shown (FR-176). No hosting service was deployed while the releases
below were current, so none of them has had a live app. By release tag:

- v0.1.0-beta.1 and v0.1.0-beta.2 have no Live app card, and their Needs
  you sends Approve and Stop unbound, so they cannot approve or stop a
  deploy on a newer API. Update the app.
- v0.1.0-beta.3 to v0.1.0-beta.6 send every Live app card command
  without the card it was chosen on. The API refuses each of them:
  Approve deploy, Stop, Waive, Try again, Return for rework, Share and
  Remove app. The card shows only the general line for `invalid_state`,
  not the reason. The deploy's approval in Needs you offers Approve and
  Stop as numbered choices, which these releases send bound to the item
  and the digest the API lists, so those work. Update the app.

The hosting service's first deployment is the release of
[ADR 0035](adr/0035-one-fenced-lease-per-app-database.md) or a later
one, and it is never rolled back below it
([The first release and rollback](../infra/hosted-apps/README.md#the-first-release-and-rollback)).

An admin's Rename of an app sets a deploy order too (FR-206). Deploy the
hosting service release that lets the worker role rename before turning
renaming on, then turn on the hosting service's `RENAMES_ENABLED` and the
account service's `HOSTING_RENAMES_ENABLED` together
([Renaming an app](../accounts/README.md#renaming-an-app)). The account
service's worker retries a rename the hosting service answers
`403 forbidden` and gives it up after 24 hours.

The owner's Rename on a live app's card (FR-205) has a switch of its own
in the API: `LEVERAGE_RENAMES_ENABLED`, off unless it is `true`. While it
is off the task page's Live app card reports `rename_offered` false, so
the Mac shows no Rename, and the API refuses Rename app with
`invalid_state`. No rename whose step comes after it is off is made:
the API refuses the step the helper reports before it calls the hosting
service. A step accepted just before it went off can still reach the
hosting service, also through the helper's resend of that call. The API
records no rename result it receives while it is off and takes it as
failed: a result on time, or a done that arrives after the request's
timeout with no newer change of the app asked for, opens Live app change
failed; a failure that arrives after the timeout opens it again only
while the timeout's item is still open; and a late result after a newer
change opens nothing. The card's name read records the address later. A
source build turns it on in `.env`, which
`compose.yaml` passes to the API. The public app's native workspace
(`scripts/runtime-prototype/native/runtime.rb`) starts the API with an
environment of its own that never sets it, so renaming stays off in
every public build. Turn it on only after the hosting service's
`RENAMES_ENABLED` is on: until then the hosting service answers the
helper's rename `404`, which the card shows as a failed rename. The
card's read of a renamed app (`read_app_name`) is not behind the switch,
since an admin's rename can change an app's address while it is off.

Agents that manage agents (FR-207 to FR-209;
[ADR 0042](adr/0042-agents-manage-agents-inside-the-owners-grant.md)) are
on by default (decided by the owner, 2026-12-08), with a kill switch of
their own in the API: `LEVERAGE_AGENT_MANAGEMENT_ENABLED`, on unless it is
exactly `false`; unset, empty or any other value is on. Setting it to
`false` turns the whole feature off: no read carries Manage agents, who
added a seat, or the plan's agents count, so the Mac shows none of them;
the owner's Connect and Change refuse the Manage agents field with
`invalid`, even as null; the seven agent calls under `/v1/agents` answer
404, as paths that do not exist; and the join instructions offer no agent
tool. The judging rules still keep an agent a seat added while it was on
from reviewing or taking jobs, and each seat's stored Manage agents
setting is kept for when it is on again. A source build turns it off with
`LEVERAGE_AGENT_MANAGEMENT_ENABLED=false` in `.env`, which `compose.yaml`
passes to the API. The public app's native workspace never sets it, so it
is on in every public build; turning it off there takes a release whose
native workspace sets it to `false`.

Outward actions an agent adds (FR-210 to FR-212, proposed in
[ADR 0043](adr/0043-outward-actions-an-agent-adds.md)) have a switch of
their own in the API: `LEVERAGE_AGENT_ACTIONS_ENABLED`, off unless it is
exactly `true`. No command, workspace setting or file the Mac app writes
sets it, and neither `compose.yaml` nor the native workspace's
`runtime.rb` passes it, so it is off in every build until an operator
sets it in the API's own environment by hand. While it is off an agent's
Add task that names actions, a new or changed action condition, an
action id or condition on a task that has neither, and turning Add
outward actions on are refused `invalid`; `start_action` takes no body;
the roster, rules and task page reads and the join instructions carry
no `agent_actions_enabled`, so the Mac shows none of its controls and
the bundled MCP server lists the agents' tools as they were before the
switch. A database not yet migrated for these fields reads as the switch
off, also when it is set, and refuses a condition or an agent's actions
`invalid`. Turning it off later keeps what was added in force: an agent's
action still waits for the owner's own approval, and a condition is still
shown, but a start no longer needs the builder's evidence.

Reading the board (FR-213 to FR-215, proposed in
[ADR 0044](adr/0044-a-project-scoped-board-read-for-seats.md)) has a
switch of its own in the API: `LEVERAGE_BOARD_READ_ENABLED`, off unless
it is `true`. While it is off, `GET /v1/board` is refused `forbidden` for
every seat, Connect and Change refuse Read the board with `invalid_state`,
the roster carries no `board_read_offered` and no seat's `board_read`, so
the Mac shows no Read the board control, and the join instructions do not
list the call. Turning it off later keeps each seat's permission and
projects. A source build turns it on in `.env`, which `compose.yaml`
passes to the API; the public app's native workspace never sets it. The
read keeps its rate-limit count in the `board_read_counts` table, which is not
replayed, and which the daily backup carries with the rest of the
database.

Subagents inside a seat's build or review run (FR-219, FR-220) have a switch
of their own in the API: `LEVERAGE_SUBAGENTS_ENABLED`, off unless it is
exactly `true` in the API's environment. No owner command, screen or agent
call sets it. While it is on, the result of a task claim and of a review's
start carries `subagents_enabled` true, which the runner reads for that run,
and the join instructions of a seat that builds or reviews say that it may
run subagents. While it is off the result has no such field and the join
instructions have no such text. A source build may set it in the API's
environment; the public app's native workspace never sets it, so it is off in
every public build.

Share's change sequence sets a deploy order. The helper sends each Share's
`share_sequence` to Set share
([hosting-api.md](hosted-apps/hosting-api.md#set-share)). A hosting
service from before the field answers `400 invalid_request` to the field
it does not know, and the helper does not try a `400` again, so every
Share from such a Mac build would fail. Deploy the hosting service
release that accepts `share_sequence` before any Mac release that sends
it, and never roll the service back past that release while such a Mac
release is out. A Mac build from before the field sends none, and the
newer service accepts that.

## Packaging a Mac release

Use a clean checkout and an Apple Silicon build Mac with Xcode and a
Developer ID Application identity; the release needs no Docker. Set
`LEVERAGE_SIGNING_IDENTITY` to the identity name or fingerprint, and
`LEVERAGE_NATIVE_INPUTS` to the folder of the native workspace's verified
inputs: the built Ruby, its gems and notices, the signed PostgreSQL 17.12
disk image, the pinned image tools build and the hosting receipt public
keys, laid out as the
[native workspace README](../scripts/runtime-prototype/native/README.md#build-on-apple-silicon)
says. `scripts/build_app.sh --native-release` then builds the app from
`git archive` of the commit and adds
`Contents/Helpers/Leverage Native Workspace.app` (Ruby, the commit's
production Rails bundle and PostgreSQL, with the build UUID and hosted mode
sealed in its API copy), the signed image builder and crane. The bundle
has no compose file and no API image; `LeverageAPIImageTag` stays in
`Info.plist` as `release-<build UUID>-arm64`, the build's identity.
`scripts/check_release_bundle_access.sh` checks those settings. For a
private rehearsal build, run `scripts/build_mac_release.sh --local-candidate`.
Its filename identifies it as unnotarized.

From the trusted Apple Silicon build Mac, run the full beta release:

```sh
scripts/deploy_mac_beta.py
```

The command selects the tip of `main` without waiting for CI, allocates the next
`v<version>-beta.<number>` tag (new beta tags use the build's source revision
number to match the version shown in Settings, or the next number above any
higher tag), and stages a single immutable release.
The operator stores the in-flight source, tag, build UUID and checksum in
its private release directory. A retry resumes that release even if
another change has merged. The source must still be on the first-parent
history of `main`. Run from a checkout
of this repository with GitHub CLI authenticated for releases and AWS
CLI profile `bot-profile` configured for the production account.

The build Mac reads the identity name from the GitHub environment variable
`LEVERAGE_SIGNING_IDENTITY` and signs locally with its unlocked Keychain.
Configure `LEVERAGE_NOTARY_APPLE_ID`, `LEVERAGE_NOTARY_TEAM_ID` and
`LEVERAGE_NOTARY_PASSWORD` once as environment secrets. The protected
`leverage-mac-release` environment supplies the Apple notarization
credentials to an ephemeral GitHub-hosted macOS job. The job keeps Apple's
notary log as a workflow artifact and stops unless Apple accepted the
submission and the log lists no issues. It then staples the ticket and
stores the signed DMG, final checksum and build metadata in a GitHub draft.
Rotate expired or revoked credentials in the release
environment. Routine deployments reuse the stored authorization. Use the
trusted build Mac only for reviewed code on `main` when signing.
The existing **Deploy Age of Lever** workflow refreshes the two CloudFront
paths if the local AWS identity lacks invalidation access. Its release
job assumes the website role with a session restricted to invalidating
this distribution. The ordinary site publish retains its checked-main gate.

The operator command records a candidate, installs the exact disk image on
the designated physical test Mac, and checks Gatekeeper and first launch.
For the installer beta, first launch must reach the hosted sign-in screen.
Public signup has separate [acceptance criteria](first-public-release.md).
For the native signup rehearsal, use a disposable
account. Create it in the app, confirm it from the email in a browser, then
return to the Mac to sign in and open the Task board.

During the beta rehearsal, use macOS URLSession to make a read-only GET
of each installer catalog URL and record the final HTTPS destination and
status. Compare the destination against that harness's exact allow-list.
Then rehearse the actual installer in a clean helper environment and
record the executable location and version.
Keep [CAIO available for the release rehearsal](mac-release-rehearsal.md). Run the same command after
resolving a failed prerequisite. A rerun prints the last step it can
verify and resumes. It reports the release complete and does nothing more
only when the tag still names the source commit the finished run
verified, the release still has the ID and asset digests that run
recorded, and `scripts/mac_release_channel.py status` shows that build
served with no switch pending; a finished run records completion only on
that same read. A run whose tag has a withdrawn build stops before it
stages or downloads anything, even when the installer or the whole release
was removed, says so, and, with no switch pending, moves its
`in-flight.json` aside as `in-flight-withdrawn-<tag>.json`, so the next run
selects current `main`.

Before it saves any checkpoint or creates a tag, the command runs
`scripts/check_migration_versions.py --history` on the source commit. A
commit that fails leaves no checkpoint, so the next run selects current
`main`; a checkpoint without a tag, left by an earlier version of the
command, pins nothing and is removed.

The check judges each first-parent step of `main` by one set of rules. A
step adds migrations only above the newest migration before it, however
many it adds. A migration file on `main` keeps its path and version. The
one exception is a late file that repeats a version another file already
holds. No database can have run it, so it is renamed above the newest, and
the file that held the version first keeps it. Once one file alone holds
the version, that file keeps it too. CI applies the rules to a
pull request's change as one more step on top of its base
(`--base 'HEAD^1'`), and to the whole history on every push to `main`
(`--history HEAD`), as the release does.

Only the documentation checks are required to merge, and branches need not
be up to date, so a red or stale migration check does not stop a merge. Two
pull requests that each pass against the same base can both land, and the
second can add a version below the first's. The push check then fails on
`main`, and stays red, and no beta is released, until a pull request repairs
it:

- A repeated version: rename the later file above the newest migration.
  The check names it.
- A late migration that repeats no version, or a migration removed or
  renumbered on `main`: do not rename it, as a database built from `main`
  may have run it. For a late migration, check that the schema comes out
  the same whichever order the migrations run in; for a removal, check what
  a database that ran it needs. Then add the path and the commit the check
  names to `ACCEPTED_STEPS` in the script, in a pull request that says what
  was checked.

Steps up to `ACCEPTED_THROUGH`, the commit `main` was on when the history
check began, are accepted as they are, as installed databases may hold
them. The check needs the whole history, including that commit.

`scripts/deploy_mac_beta.py` also keeps a CycloneDX SBOM of the released
disk image, from `scripts/make_sbom.py`, in its private release directory
as `<build UUID>.cdx.json`. Before it allocates a tag or starts a build, it
checks that the SBOM of the source commit can be made. A new release's
commit is recorded only after that check passes, so after a failure the
next run selects checked `main` again. Once the downloaded, notarized and
stapled disk image has matched the build record and its source stamp, and
CAIO has attested its build UUID, commit and digest, the command makes and
checks the SBOM in a private folder. The SBOM must name the SHA-256 that
CAIO attested, or the release stops and nothing is kept, so the build UUID
stays free for a retry. The command then links the SBOM into place.
That never replaces a file: if an SBOM for that build UUID is already
kept, it must be byte for byte the same, or the release stops. Both steps
run the generator from the release checkout and read its inputs from `git
archive` of that commit. The SBOM records the commit, the version and the
disk image's file name and SHA-256, so it fails this check against any
other disk image:
`python3 -I scripts/make_sbom.py --from-commit <commit> --version <version>
--distribution Leverage-macOS-arm64.dmg --check <build UUID>.cdx.json`.
`scripts/build_mac_release.sh` writes no SBOM: its disk image is not the
file that is released.

The kept SBOM is also a release asset, `Leverage-macOS-arm64.cdx.json`,
beside the installer. While the release is still a draft, and before a
stamped release's appcast is signed, the command checks that the SBOM is
not on the release, records its SHA-256 in `in-flight.json` and uploads
the kept file. It then reads the release back, and the asset's GitHub
digest must be that SHA-256, with the other assets unchanged, or the
release stops unpublished. The appcast is signed and uploaded only while
the release holds exactly the assets that check verified, the SBOM
included. Every later read of the release, up to the completion record,
binds the asset to that digest, so the published SBOM names the SHA-256
of the installer beside it. Just before `promote`, the published release
must still have every verified asset, by ID and digest, for either kind of
installer, or nothing is promoted. A rerun that finds the SBOM on the
release uploads nothing; if its bytes differ, the release stops and the
asset is never replaced. A rerun whose checkpoint records another SBOM
digest stops before any upload. An interrupted upload's empty asset is
cleared only when the checkpoint records this SBOM's digest; a run that
refuses to clear it records nothing, so a rerun refuses too. A published
release without its SBOM stops unchanged and is not promoted.
`scripts/mac_draft_assets.py verify`, which a rerun of
`scripts/stage_mac_installer.sh` and the notarizing workflow call, accepts
the SBOM and the appcast only on a finalized draft, and requires each to
keep its asset ID and digest across its reads.

The SBOM lists what the public installer ships. For the native workspace:
Ruby, and the OpenSSL and libyaml linked into it, by the source archive
digests `build-ruby.sh` verifies; the production gems Bundler installs on
Apple Silicon (from the locked gems in `DEPENDENCIES` that the Gemfile does
not put only in its `development` and `test` groups, the `arm64-darwin`
variant of each gem, else the source gem, and the gems that variant depends
on, with their checksums); the libraries compiled into those gems (libpq
18.6, OpenSSL and MIT Kerberos in `pg`, libxml2, libxslt, zlib, libiconv
and libgumbo in `nokogiri`, libev in `nio4r`, OpenSSL in `puma`); the
Bundler Ruby ships, which must be the lock's `BUNDLED WITH`; and PostgreSQL, by
the version and disk image digest `package.py` checks. For live apps: the
signed image builder and crane, by the image tools build, executable
digests and crane version `helper-input.json` pins; `package.py` refuses a
build whose copies differ. And the pinned Sparkle revision. The Docker API
image of source builds, the hosted accounts and hosting services are not in
it. It omits what a build pulls in without a pin, such as what the image
builder's signed guest media hold.
Build provenance attestation is not done: the app is built and signed on
the release Mac, not in GitHub Actions, and none is added, as decided on
the owner's behalf on 2026-12-04
([question 55](IMPLEMENTATION.md#questions-for-the-owner)).

The generator reads only these forms, and refuses anything else. A refusal
stops a new release at the check before its tag and its build, before
anything is signed:

- `api/Gemfile.lock` with only the `GEM`, `PLATFORMS`, `DEPENDENCIES`,
  `CHECKSUMS`, `RUBY VERSION` and `BUNDLED WITH` sections, not `GIT` or
  `PATH`. Every `GEM` line is a source line, a gem or a gem's dependency.
  Every `DEPENDENCIES` row is in Bundler's form, `name`,
  `name (requirements)`, either with a trailing `!`. `PLATFORMS` must name
  `arm64-darwin` or `ruby`. Each gem it reaches has one locked version.
  `BUNDLED WITH` names one version.
- `api/Gemfile` with no `platforms` or `install_if` block, no block other
  than top-level `group :a, :b do` … `end`, no `group:` option and no `gem`
  line continued on the next line. A gem whose every `gem` line has a
  `platforms:` option that names no `ruby` or `mri` platform, or sits in a
  group block of only `development` and `test`, is left out, with what only
  it needs. A gem in `DEPENDENCIES` that is not locked must be one of these.
- `scripts/runtime-prototype/native/build-ruby.sh` with exactly one
  `verify <name>-<version>.tar.xz|gz <SHA-256>` line each for `ruby`,
  `openssl` and `libyaml`.
- `scripts/runtime-prototype/native/package.py` with one
  `PG_VERSION = "major.minor"` and one `PG_SHA = "<SHA-256>"` line.
- `scripts/runtime-prototype/native/helper-input.json` with `build_id`,
  `crane_version` and the SHA-256 of `MacOS/crane` and of the image
  builder's executable.
- `scripts/runtime-prototype/native/gem-libraries.json` with `bundler` and,
  under `native_gems`, each gem with compiled code by `name@version` (with
  `-platform` for a platform variant). Each lists its libraries with
  `name`, `version`, `purl` and an optional upstream source `sha256`.
  Every gem named there must be one the SBOM lists. In the build,
  `gem-libraries.rb` checks the bundle against this file: the shipped
  Bundler, the set of gems with compiled code and each library's version.
  The release stops if any of them differs.
- `mac/Package.swift` declaring Sparkle once, as
  `.package(url: "https://github.com/sparkle-project/Sparkle", revision:)`,
  outside `#if`, comments and string literals. The version is the
  `// x.y.z` comment after it when that comment holds only the version,
  and the revision otherwise.

### Release status and rollback

The production channel owns the download at `/download/mac` and the
[build manifest](https://ageoflever.com/.well-known/leverage-releases.json).
The marketing deploy preserves both objects. A draft candidate gets a
build UUID and sequence before its first launch. The release command
publishes the rehearsed GitHub asset, verifies its SHA-256 anonymously,
and promotes it. CAIO downloads the GitHub asset and the apex and www
URLs and checks that their bytes match the tested DMG. The public
release record includes its source commit and build identifier.

A running public app reads the manifest before offering **Update App**.
An installation directly in Applications or the owner's Applications folder
can install a newer approved build in place. Choosing Update App is the
owner's consent: Sparkle's window shows the download and installation, and
the app relaunches without asking again. The helper stops as part of the
ordinary quit sequence. A copy that cannot update in place, such as a source
build, opens the verified download and says why. A failed update names the
phase that failed: the feed, the download, verification or installation.
Where the download helps, the failure alert offers it: once the offer is
confirmed again, it opens that release's own tagged disk image, or
`/download/mac` when the update rejected that image. A recheck that cannot
read the manifest says so, not that the update is gone. A release withdrawal still uses the Update
required screen. Development checks
cover the update callbacks, signed feed and installer bytes. A complete upgrade
between two Developer ID builds, including workspace migration after relaunch,
is awaiting rehearsal on a separate Mac. An ordinary quit cancels an
unconfirmed staged update and waits for Sparkle to finish its update cycle.
If extraction stalls, Quit can remain pending. A crash or Force Quit can
leave Sparkle to finish a previously staged installation. On relaunch, the new app checks its own
release status before it opens the workspace.

Public builds embed Sparkle 2.9.5 and Leverage's Ed25519 public key. On the
trusted release Mac, use the pinned Sparkle distribution's `generate_keys`
tool with `--account leverage-production` to provision that product's key
in the Keychain. Keep access to the signing account across releases. After
Apple staples the DMG, the release command signs the DMG and its single-item
`Leverage-appcast.xml` and attaches the appcast to the same GitHub release.
Existing staged releases without updater metadata keep their download path.
[ADR 0027](adr/0027-owner-initiated-mac-updates.md)

To withdraw a release or select a previously approved compatible build,
use the same production profile and the release channel tool:

```sh
scripts/mac_release_channel.py withdraw --build-id "$withdrawn_build" --replacement "$approved_build"
```

Inspect an interrupted switch with `scripts/mac_release_channel.py pending`.
To reject a build during promotion, run `scripts/mac_release_channel.py
abort --build-id "$withdrawn_build"` on the original release Mac. The
channel restores its previous S3 object version. Back up the release
directory, including the random `channel-operator` identifier. Retire
the original writer before restoring that identifier to another Mac.
After a deliberate abort, archive the matching `in-flight.json` with
the receipts and start the next deployment from a corrected commit. If
CAIO rejects a candidate before promotion, withdraw its registered UUID
and archive that file before starting the corrected release.

Do this by hand when a draft was withdrawn or aborted without a run to
do it, for example when you withdraw a draft that a later run has not
yet seen, and a newer `main` commit must be selected. First confirm that
`in-flight.json` in the private release directory records that draft's
`commit` and `tag`; if it records another release, leave it. Then rename
it, within the private release directory, to the name
`archive_checkpoint` in `scripts/deploy_mac_beta.py` gives it:

```sh
cd "<private release directory>"
mv -n in-flight.json "in-flight-withdrawn-$tag.json"
test ! -e in-flight.json || echo "name taken: use the next free -2, -3 suffix"
```

If that name is taken, the script writes `in-flight-withdrawn-$tag-2.json`,
then `-3`, and so on; do the same. `mv -n` never overwrites an archive, and
the `test` shows when it refused. With
no `in-flight.json` the next run selects current `main`. v0.1.0-beta.10
was set aside this way before v0.1.0-beta.11 was released.

Omit `--replacement` when withdrawing the current build with no safe
alternative. The permanent link then serves availability information.
Preserve build IDs, withdrawals, sequences and release history. Verify
the anonymous download on both hostnames after rollback.

When a build is promoted or withdrawn, update the supported-versions table
in [SECURITY.md](../SECURITY.md) in the same change: only the newest
approved build receives security fixes.

The production bucket has S3 versioning enabled. When rolling back the
website itself, publish the earlier static files with the current deploy
script so it preserves both release keys. If a legacy sync overwrites a
key or adds a delete marker, inspect the S3 versions for both keys and
restore the matching last approved catalog and DMG by version ID. Check
the build ID and SHA-256 against the CAIO receipts, then refresh and
verify both HTTPS hosts before resuming promotions.

A first installation needs an online entry for its exact build. During a
temporary outage an installation can use its cached positive status only within
both the seven-day release budget and the owner's remaining offline allowance.
On a known withdrawal the Mac stops serving work and offers the replacement,
previously saved exports, and help. The public API and sweep also check the
local status when the app is closed. A new build checks migration history before
starting the API. If an existing schema needs migration, the backup service
saves a private `before-upgrade-*.dump` under the server's backups folder and
proves it restores, migrates and passes replay in a staging database before
upgrading the live database. Preserve these files separately from the daily
rotation. A downgrade facing an unrecognized migration stops. Open a
compatible release or follow the restore procedure on a separate copy.

Opening an earlier build on a Mac that has run a later one is not a
supported path for the owner: updates go forward, and a withdrawal is an
operator action. Known limits when it is done anyway:

- An earlier build knows nothing of `revoked-leases/` or of the hosted
  session a lease names. It reads the Keychain alone. A Leverage account
  session that the Keychain kept at Sign out, and that the account
  service has not revoked, opens the workspace in such a build when it is
  online. The later build says so on the Sign in screen for as long as
  that is the case, and tries the revocation again at every launch.
- An earlier build writes its lease without the hosted session's name.
  The later build needs the internet once more before it opens offline.
- What an earlier build writes to `subscription.json` after the later
  build moved that file aside is not shown by the later build: notes on
  a failed payment written there stay in that file, set aside again. The
  earlier build finds no file and shows none of the later build's notes.
- An earlier build announces a failed payment by its own record, so it
  can announce one the later build already announced.

### Native runtime budgets

The native workspace's first start and installed size have budgets. They
are the figures measured on signed v0.1.0-beta.9 on the shared
development Mac on 6 December 2026. The first start is a new workspace's
start to a healthy `GET /v1/health`, 10.05 s, as opposed to the 5.49 s
reopen of an existing workspace. The app was 637 MiB
([runtime evaluation](beta-setup/runtime-evaluation.md#native-workspace-resources-against-the-beta-december-6-2026)).
A release whose first start on that Mac is over 12 seconds, or whose size
is over 700 MiB, is flagged in the release record for the owner. No
automated check enforces this; whoever cuts the release measures both and
compares them. Both figures were accepted as shipped by an overnight
ruling of the orchestrator under the owner's delegation on 2026-12-07,
which the owner confirms
([question 70](IMPLEMENTATION.md#questions-for-the-owner)).

Option, not built: fetch the image builder on the first Deploy instead
of bundling it, which would bring the app to about 247 MiB (an estimate
from the ruling, not measured).

### Opening an existing workspace with a public build

The public build opens the native workspace in
`<support folder>/native`. It does not open a workspace an earlier beta
kept in Docker; before the native workspace has data, it offers to move
that workspace into it, as
[its README](../scripts/runtime-prototype/native/README.md#moving-a-docker-beta-workspace)
describes. Leave the beta's support folder and Docker volume in place and
keep the beta's export: the move keeps them as well. A workspace the
native build created reopens in a later native build, which backs it up
and verifies the backup before it migrates.

Keep the existing support folder and database. After signing in to the
Leverage account, enter the earlier local password in the app when asked.
The [release requirements](first-public-release.md#one-leverage-account)
describe how that proof links the restored or upgraded workspace to the
owner's account.

A VM reboot can resume a valid lease offline. If a forward clock step
expires the lease early, correct the Mac's date and time and sign in
online as the workspace owner. A verified grant reopens the workspace.
You can sign in without signing out first.

An offline lease kept by an earlier build names no Leverage account
session, and nothing that build stored says which account the stored
session is of. The first launch after the upgrade therefore needs the
internet once: the account service says whose the session is, the lease
is renewed for its own account and bound to that session, and offline
access works as before from then on. Until that check the lease is kept
and opens nothing offline.
[FR-053](PRD.md#hosted-workspace-access)

The device API uses Linux `CLOCK_BOOTTIME`, which advances during a
suspension managed by the guest kernel. How Docker Desktop's VM advances
that clock while the Mac sleeps is unverified. The device API also measures
wall-time advances and enforces the original wall expiry.
[Linux clock reference](https://www.man7.org/linux/man-pages/man2/clock_gettime.2.html)

Time while the system is stopped and the wall clock is held back is
unmeasurable. An abrupt restart can lose about one minute of uncheckpointed
time during normal checks. Rollback followed by clock slew can spend extra
budget bounded by the total wall-clock corrections. Online validation
restores access after early expiry. If the sweep stalls and the VM reboots,
time with no lease check granted no workspace access and is outside the
checkpoint guarantee.

The app shows when you can submit the earlier local password again. A new
account may have to wait for the shared retry window when the workspace's
retry pool is full.

`scripts/e2e_hosted_lock.sh` exercises a verdict across a lock with the
hosted device API, helper and reference runner, using disposable data and
stand-ins for account grants and provider tools. Run it with the
`lev-hosted` test project down so it can start its own database.

## The first run

Before you add a login, read what the providers' terms say. A login runs
the provider's own tool under your account. A provider may not allow its
tool to be driven by another app, or work to move between two logins of
one provider, and may suspend an account. Google's documents say neither is
supported on consumer plans. The providers' documents were read by AI
agents on 2026-11-18, and not all of them in full, so read your provider's
terms yourself before relying on that reading
([provider terms check](research/provider-terms/README.md),
[PRD Risks](PRD.md#risks)). An API token is the alternative to a login.

1. Open `Leverage.app`. It starts Docker Desktop if needed, writes its
   server folder and starts the containers; the first start takes a few
   seconds once the images are on the Mac.
2. Create the sign-in: an email address and a password of at least 8
   characters. There is no way to recover a forgotten password.
3. In Credentials, choose Add credential, pick a provider, name the login,
   and sign in to the provider's tool when Leverage asks. Whether the
   tool's own window opens by itself for Claude, Codex and Grok remains to be verified;
   for Gemini, sign in to Antigravity yourself first, since it has no
   sign-in command. Leverage checks that the tool is installed (offering to
   install it where it can), that the login is signed in, and that it
   answers a test prompt.
4. In Agents, choose Connect. Choose "Native: run on my login" and pick
   a login. General is selected by default. For a first task with the
   shipped defaults, connect two General agents on different
   providers that support review. You can also connect a Builder and a
   Reviewer on different providers, and an Orchestrator that can share
   either login. A seat the app runs starts at once. Rules, at the foot
   of the left pane, lists the rules and turns each on or off.
   Rules > Workspace settings sets the lease length, check timeouts,
   maximum rounds, re-run limit and recovery time ceiling.
5. Choose Add task, fill in the form and save it. The task waits in
   Backlog, "Checking the details", until the orchestrator has checked it;
   then it goes to Ready, the builder claims it, the reviewer reviews it,
   and it reaches Done; the task page shows each step in its log and its
   Timing section. A task the check sends back says why on its card and
   its page.

For a missing tool with a documented installer, Add credential and setup
offer Install and a manual command to copy into Terminal. The helper log
names download, execution, executable discovery and version checking.
If the app stops waiting for an install, use Check install status to
follow the same request. Restarting the helper ends unfinished install requests.
If a pickup stalls without a restart, Retry install can replace it after
15 minutes. The manual command is available throughout. If you install
manually while Add is still checking, it detects the executable and
continues. If Add has timed out, choose Retry next to Cancel to check the
installed tool.

When a check waits and no seat counts as present for the orchestrator,
the health line and Needs you show the offline state. A General seat
busy building or reviewing cannot take a check. A question goes to the
owner at once when no Orchestrator seat is enabled and no General seat
can take the question now. An outward action waiting for an approval job
goes to the owner after two queue timeouts if the job is never claimed.
The default is four minutes.

The app runs its managed seats while the app is open. Closing the window
keeps those seats running. Quitting the app stops those seats. The server
containers continue to run.

### Connect a seat by prompt

In Agents, choose Connect, select a role and choose
"Prompt: paste into any agent". Choose "By HTTP calls" or "Through MCP" under
How it connects, then connect the seat. Copy the one landing prompt and
paste it into an agent on the same Mac. The prompt contains the seat's
token and the loopback address. It tells the agent to fetch `GET /v1/join`
using that token, then follow the instructions and keep polling for
work. Keep the prompt private. Copy puts it on this Mac's clipboard only,
not on the owner's other devices, and marks it so that clipboard-history
tools that honour the mark skip it. The roster labels
the seat "Connected by prompt."

A token passed on a command line can be read by every other account on
the Mac for as long as that command runs, through the process list. The
prompt and the HTTP instructions therefore tell the agent to keep the
token in a file in a folder only its own account can read, and to send
the header from that file (`curl -H @file`). An agent that puts the
token in a command anyway exposes it that way until the seat is
removed. Through MCP the token is in the settings that start the
bundled server, which passes it in the child's environment.

To give the agent another landing prompt, choose **Remove** in the roster
and connect a new seat. The removed seat's next call answers `401` and the
agent stops. A Working task goes back to Ready, a review is released, and
a held job runs to its timeout. A pending submit, pending pass or provisional
claim is cancelled. Any open approved or started actions on a Finishing task
come to Needs you as "Unconfirmed action".

### Restart an agent the app runs

Agents shows whether Leverage will start an agent that stopped on its
own. If it stops repeatedly, **Start** in Needs you requests a fresh run
and restores the restart budget. **Open Agents** opens the roster. See
[Restarting agents](PRD.md#restarting-agents) for the schedule and what
clears the count during a run.
To inspect an error locally, use the agent's run log under
[Where things live](#where-things-live). App upgrades also schedule
eligible errors already recorded in the database.

### When the Mac sleeps and wakes

Leverage does not manage sleep. Nothing under `mac/Sources` holds a power
assertion, asks macOS to stay awake or listens for a sleep or wake
notification, so a Mac set to sleep while agents work will sleep. Keep it
awake yourself while work runs. What follows is what the code does on its
clocks; no step of it has been run through a real sleep and wake.

- **Leases are due times, not countdowns.** A lease is a `lease_due_at`
  time, one lease length (the workspace setting, 3600 seconds by default)
  after the command that granted or renewed it. The time comes from
  PostgreSQL's `clock_timestamp()` in the Docker VM, read under the
  workspace lock, and never earlier than the workspace's last event. A
  lease whose due time has passed is treated as ended by every read at
  once, and the next command on the task or the sweep writes its
  `lease_expired` event. A sleeping Mac neither pauses
  nor extends a lease. This depends on the VM's clock catching up when
  the Mac wakes, and how Docker Desktop's VM does that is unverified. If
  the clock stays behind, leases and timers end later than the wall
  clock says.
- **The sweep catches up in one pass.** `api/bin/sweep` makes a pass
  every 15 seconds, waiting with the monotonic clock of its container.
  Each pass applies everything due in every workspace, 100 timers to a
  batch, so a long sleep is caught up by the first pass after the VM
  runs again. How soon that is has not been measured. A pass that fails
  is logged and the next one runs on time.
- **A run that wakes after its lease ended is stopped.** The runner
  waits between heartbeats with Swift's `Task.sleep(for:)`, whose default
  clock counts time asleep. The wait is a third of the lease that is
  left, at most 10 minutes. On waking, its heartbeat is refused
  `lease_expired` when the lease ended, and the runner ends the flow and
  the tool. When it did not end, the heartbeat renews it. How each provider's tool
  behaves when the Mac wakes under it, for example whether its own
  network connection survives, is unverified. A run that stops with an
  error follows [Restart an agent the app runs](#restart-an-agent-the-app-runs).
- **The hosted workspace lock.** The Mac's offline allowance counts Mac
  sleep and the device API's counts the VM's boot time; see
  [Opening an existing workspace](#opening-an-existing-workspace-with-a-public-build).
  While a public build's workspace is locked, the sweep still ends
  leases and fires timers, because it runs as the app, but every command
  from a seat, the helper or the owner, except signing in and out, is
  refused `workspace_locked`, so
  heartbeats fail and leases can lapse. Due error restarts are the one
  timer the lock defers: the seat keeps its attempt count and its
  deadline, and the restart runs after access returns.

Tests of all of this move the clock by writing times into rows and by
passing a clock to the sweep loop (`api/test/engine/sweep_test.rb`,
`clock_step_back_test.rb`, `leases_test.rb`, and for the lock
`api/test/interfaces/hosted_owner_session_test.rb`) and by giving the
runner's heartbeat its own timing. They are simulated clocks.

### Connect a seat through MCP

Choose "Through MCP" when connecting by prompt. The agent first fetches
`GET /v1/join?connection=mcp` over HTTP. The response gives it the
settings to add to its MCP client or ask you to add. The client uses
these settings to start the bundled server and speaks MCP with it over
standard input and output. If the app bundle moves, update the path in
the client's settings.

| Setting | Value |
| --- | --- |
| `command` | The absolute path to `Leverage.app/Contents/MacOS/LeverageMCP` |
| `LEVERAGE_API_URL` | The loopback URL from the landing prompt |
| `LEVERAGE_SEAT_TOKEN` | The token from the landing prompt, passed in the child's environment |
| `LEVERAGE_SEAT_ROLE` | `general`, `builder`, `reviewer`, `planner` or `orchestrator`. If omitted, all agent tools are listed and the API still enforces the seat's role |

The app passes its bundled executable path to the API through Compose
as `LEVERAGE_MCP_COMMAND`. If you start the server from the repository,
set `LEVERAGE_MCP_COMMAND` to the absolute path to `LeverageMCP` before
starting Compose. When the API has no usable path, the join instructions
tell the agent to ask you for it.
Keep any client settings file containing the token readable only by
the owner's Mac account.
[ADR 0014](adr/0014-the-mcp-server-is-a-swift-program-over-standard-input-and-output.md)

### Files a General agent's tool may read

Leverage supplies a General seat only text, from these places:

| What | Where it comes from |
| --- | --- |
| The join instructions | `GET /v1/join`, rendered per request from `api/config/join_http.md.erb` or `join_mcp.md.erb` with the seat's allowed calls, permissions and the `work_rules` and `job_rules` of `api/contract/roles.json`. The landing prompt only points at it |
| A build or review briefing | `Briefing.for`: the project's brief, the contract, the rules that apply, answers, tags and comments, plus the General seat's `work_rules`. Its `role_file` and `role_file_version` are null and its hash has no role file part |
| A job's material | `JobInputs.for`: the task's contract and the check's inputs, with `role_file` null and the General seat's `job_rules` set |
| A prompt the runner builds for an app-run seat | The runner, from the same briefing or job material, without a "Your role" section |

The four role files in `api/config/role_files/` (builder, reviewer,
planner, orchestrator) go to seats of those roles only. A General seat
gets none of them, the runner writes no file into a work folder, and
Leverage supplies no skill file or other Markdown file. Both join
instructions tell a General agent to disregard earlier builds and reviews
when it takes a job, and to start a fresh context when the client
supports it. The General eval covers only the fresh job prompts on
app-managed default models.

Your provider's tool can still load its own instructions. Claude Code may
read `CLAUDE.md` in the work folder. Whether the runner's
`--setting-sources user` prevents that is unverified. Codex reads
`AGENTS.md` in the work folder and under `CODEX_HOME`. For an API token's
run the runner sets opencode's environment to ignore project
configuration, `AGENTS.md` and `CLAUDE.md` (`OpenCodeTranslation.swift`);
no real opencode run has been made to confirm it. Which files Antigravity
and Grok Build read from their work or home folders remains unverified.

### Folders a tool may change

A build's tool is started in the folder the task's "Where the work is"
names, in a mode that lets it edit files, and it may change anything
inside that folder. Name the project's own folder, not a folder that
holds other things. An agent may write that field too, so the runner
runs no tool, for a build, a review or an outward action, in:

- the Mac's root, your home folder itself, or a folder above it;
- Leverage's support folder, a folder above it or anything in it, except
  the folder the builder made for a task under `work/`;
- `~/Library`, except folders inside `~/Library/CloudStorage` and
  `~/Library/Mobile Documents`, where cloud drives keep documents.

A link to one of these folders is refused as well. A task that names one
is given back like a task whose folder does not exist, and the seat's log
says that its work reference names no folder a tool may be run in. Other
folders that hold secrets, such as `~/.ssh` or a tool's own settings
folder under your home folder, are not refused.

#### Project checks and commits

The feature is off by default. To offer it, set
`LEVERAGE_BUILD_COMMANDS_ENABLED=true` in the API server environment
and restart the API. For a Compose install set it in `.env` and recreate
the API container. The owner opens a project and enters one build
command per line. Start with a trusted project and a command such as
`make check` or `swift test`. Clearing the list removes the grants.
Turning off the server setting hides the controls and retains the list.

The project can change what its checks do. Only approve code you
trust. The list grants commands to criterion and blocker builds. It
does not revoke permissions the tool already has. A build can add
arguments to a command. Check the reported invocation before relying
on a result.

- Claude Code 2.1.325 receives scoped Bash rules and sandbox settings.
  The local probe refused an unlisted target and blocked a loopback
  connection without retrying outside the sandbox.
- Codex 0.169.0 runs in its workspace-write sandbox. It can run other
  commands too. Its local probe also blocked the network request.
- Other versions, Antigravity, Grok and opencode receive no project
  grants. Assume they can run other commands and reach the network
  with locally available credentials.

A build that submits evidence leaves its changes in the work folder.
Open the task's run to review the file list, tool-reported checks,
evidence and suggested message. Missing exit codes are unknown. Review
your own diff and Git configuration before staging. Ignored files and
changes by other people can appear, and the walk skips Git metadata.
An incomplete walk lists its limits. The runner never stages or
commits. Copy the suggested message as plain text, review it and use
your own Git client.

Run `scripts/real_harness_facts.sh --project-checks` on the Mac to
recheck both installed CLIs using temporary Git folders and local
model replies. It needs no provider account.

## Where things live

| What | Where |
| --- | --- |
| The support folder | `~/Library/Application Support/leverage` |
| The server's compose file and its `.env` (database passwords, `SECRET_KEY_BASE`, port, image tag), made once | `<support folder>/server/`, folder mode 0700, files 0600 |
| The containers (source builds) | Docker Compose project `leverage-app`: services `db`, `api`, `sweep`, `backup` |
| The public build's workspace | `<support folder>/native/`: the PostgreSQL cluster in `postgres/`, `database-secrets.json` (mode 0600) and `runtime.lock`, which the runtime holds while it runs; `<support folder>/native-build` names the last build that started it, and `<support folder>/native-release-status/status.json` is its release record, which its API reads. A Docker beta's own stays in `server/release-status`, which the public build never writes |
| The daily backups | `<support folder>/backups/leverage-<UTC time>.dump`, folder mode 0700, each file 0600 |
| The last Needs you item the app announced | `<support folder>/inbox-cursor`, one number, mode 0600 |
| Where the owner stands with first-run setup | `<support folder>/setup-progress`, one word, mode 0600 |
| The subscription's state as the Mac last learned it (FR-023) | `<support folder>/subscription-accounts-v3.json`, mode 0600: the status, the plan and its dates, a failed payment's amount, dates and the subscription service's id of its invoice, and the payment method's kind and, for a card, its brand, last four digits and expiry (FR-016), with the owner's notes on a failed payment, kept per hosted account id and shown only to that signed-in account. No write drops a note: when the state kept is no longer that failed payment, its notes move with it to the account's `earlier` list in the same file and come back if that payment is kept again. If any part of an account's is there and cannot be decoded when that account is saved (its state, its `earlier` list or one payment of it, a note, its undecided payment; a field this build cannot read, a value of another type, or a status that disagrees with the failed payment or notes the entry holds), the whole file is first copied unchanged to `subscription-accounts-v3-unreadable-entry.json` (then `-2` and on), the part is kept as it was written under `unreadable` in the file, and the notes that can be read from it go to the next failed payment kept for that account. The copy holds the original bytes; nothing removes it. An earlier build's `subscription.json` names no account: the public app moves it aside unchanged to `subscription-v1.json` at its start, never deleted, and nothing of it, its notes included, is shown to any account. No released build wrote `subscription-accounts.json`, the version 2 file of source builds between the releases: it is moved aside unchanged at the app's start to `subscription-accounts-v2-original.json` and never read, so a source-build user no longer sees the notes written under it. This build writes nothing to `subscription-accounts.json`. While a set-aside `subscription-v1.json` is there and cannot be read, no failed payment is announced; a whole copy under the same name, or its removal, ends that. A build rolled back to keeps writing its own file and leaves the version 3 file in place; see the limits under [Release status and rollback](#release-status-and-rollback). A failed payment kept while the set-aside files cannot be read is kept as undecided, and announced, or not, by the first save that can read them |
| Sign-outs not yet acknowledged by the device API | `<support folder>/revoked-leases/`, the record of revocations: one empty file per lease, named by the SHA-256 of its local token, `pending` when no lease could be named, `session-<SHA-256>` or `session-unknown` for a hosted session signed out on this Mac, and `account-<SHA-256 of the account id>` for a Leverage account whose deletion the account service confirmed. Any other file there is ignored. A lease's file, `pending` and `session-unknown` each block every lease and every Leverage account session: nothing is reopened or renewed while one is there. A `session-<SHA-256>` file blocks only the Leverage account session it names, which is never used again on this Mac, and the lease validated with it; another session of the account still signs in. An `account-<SHA-256>` file blocks every lease of that deleted account, whichever sign-in granted it, and no other account; it is never removed, and removing it by hand restores nothing, since the account service refuses the account. While the folder cannot be read, no lease is reopened or renewed. A folder that cannot be read revokes nothing: restore its permissions (mode 0700, the owner's) and open the app again, and the offline time left is still there |
| The API | `http://127.0.0.1:<port>`, the first free port from 47130 to 47139, kept in `API_PORT` in the server folder's `.env` |
| A Claude or Codex login's settings | `<support folder>/accounts/<credential id>/` |
| Pending local credential cleanup | `<support folder>/pending-removals/<credential id>`, empty files |
| Tools Leverage unpacked | `<support folder>/tools/<provider>/` |
| Where a provider's tool is looked for, and its `PATH` | `<support folder>/tools/<provider>/`, `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, then each harness's extra folders (opencode's `~/.opencode/bin`); for Grok Build alone `~/.grok/bin` comes first, where the helper installs it; the helper's own `PATH` is searched last but is not passed on. Only `LEVERAGE_TOOL_DIR` when it is set |
| A task's folder when the task names none | `<support folder>/work/<task id>/` |
| A run on an API token's own folder (FR-069) | `<support folder>/runs/<run id>/`, mode 0700, holding no secret; the runner removes it when the run ends and the helper empties `runs/` when it starts |
| Logs | `<support folder>/logs/app.log` (the app: why the server or its services did not start), `logs/helper.log` (the helper) and `logs/seat-<id>.log` (each run); the public build's server writes `logs/native-workspace.log`, a source build's is read with `docker compose -p leverage-app logs api sweep` |
| The owner's session and device token | The login Keychain, service `leverage`, accounts `owner-session` and `owner-device-token` (the device token outlasts sign-out and is cleared after a confirmed account deletion) |
| What the API answered | Nowhere on the Mac: the app, the helper, the runner and the MCP server call the API with no URL cache and no cookies |
| The appearance choice | The macOS preferences of the app bundle (`local.leverage.app`), key `appAppearance`; not under the support folder, so `LEVERAGE_SUPPORT_DIR` does not separate it |

Versions before this one kept a URL cache: each answer of the API and
its request, with the bearer token, in plain files in
`~/Library/Caches/local.leverage.app` and, for programs run outside the
app, `~/Library/Caches/LeverageHelper`, `LeverageRunner` and
`LeverageMCP`. Each program now removes its own `Cache.db`,
`Cache.db-shm`, `Cache.db-wal` and `fsCachedData` there when it starts.
After moving from such a version, sign out and in again once, which ends
the owner session those files held, and remove and connect again any
agent that connected on its own, whose token does not change by itself.
You may delete the four folders.

After sign-in, the row under the system health line shows the sign-in
email. Open that row to reach Settings or Sign out. The Leverage menu
also offers both actions.

For an API token, choose Add credential, pick an API token provider,
name the credential and paste the token into the secure field. The
bundled helper saves a verified token and its provider in a generic
password item, service `leverage API token`, account the credential ID.
The default macOS setup uses the login Keychain. A custom default or
search list affects where the file-based Security API stores and finds
the item. A rebuilt app may prompt for Keychain access. Tokens stay on
this Mac. If an item has no saved provider, Remove and Add it again.

Remove first deletes the server row and its readings. The app tries to
record the confirmed credential ID in the support folder and sends the
cleanup request to the running helper even if recording fails. The
helper deletes the Keychain item and removes settings folders it can
verify, including private folders made by earlier versions. A folder
whose ownership Leverage cannot verify is kept, as are shared Mac
sign-ins. The app resends pending cleanup when the helper starts. The
helper clears the pending ID after deleting any saved token and either
removing the folder, finding it absent or keeping it because ownership
could not be verified.
Readings are kept with their credential. The sweep deletes finished
and failed read requests after seven days.

An Add saves the token or signed-in settings folder before the helper
reports that its checks passed. If the helper stops before sending the
result, or the server definitively refuses it, the helper removes what
the Add saved. If a reply is lost, the helper retries with the same key.
A credential the server activated stays usable even if the helper never
receives confirmation. At the next start, the helper checks the
workspace's credential list before taking new requests.

An interrupted Add, an app that quits between a Remove and its cleanup
record, or a database replaced or restored from a dump older than a
credential can leave local state outside that list. What is left
is a Keychain item (service `leverage API token`, account the credential
ID) or a folder `<support folder>/accounts/<credential id>/`. A helper
with the start-up sweep deletes the ones marked with its workspace when it
starts. Before deleting one by hand, confirm that no installation on this
Mac lists its credential, as described after [Restoring](#restoring): an
item marked with another workspace is that workspace's credential.

## Where the log is, and what destroys it

The event log and every other record of the workspace are in PostgreSQL, in
the Docker volume `leverage-app_db-data`. The log cannot be rebuilt from
anything else. The `backup` service dumps the whole database once a day
into `<support folder>/backups`, a folder outside Docker
([Backups and restore](#backups-and-restore)). So the volume is lost by any
of these, and the log can then be restored from the newest dump made
before the loss, losing what was written after it (at most a day). Check
the dump's time and size: the backup makes no dump of a database that
holds no workspace, so the volume's loss alone adds no dump, but once the
owner signs up again on the new database its dumps are small and newer:

- `docker compose -p leverage-app down --volumes`, or removing the
  `leverage-app` project with its volumes in Docker Desktop;
- `docker volume prune` (or `docker system prune --volumes`) while the
  containers are stopped;
- resetting Docker Desktop to its factory defaults, or uninstalling it.

Delete content clears the live database. Existing dumps follow their
normal retention and can hold older task content.

The log is lost for good when the volume and the backups folder are both
lost: by deleting the support folder as well, or by losing the Mac's disk.
Nothing copies the dumps off the Mac.

Migrations only go forward from the Core loop milestone on: a release that
changes the schema adds a migration and never rewrites an earlier one.

The App round 1 migration folds each task's old goal into its details
before dropping the goal column. For the handling of empty or duplicate
text, see [UI-1](../api/contract/decisions.md#app-round-1-ui).

One migration changes rows and no table: it rebuilds, from the log, the
steps of every task that began as an Imaginarium idea with its checks.
Those steps were stored wrongly until the step tracker read the criteria
that `task.created` lists, and the replay test
(`leverage:verify_log`) now finds each such row. The migration runs once,
when the updated server first starts, writes no event and leaves a
database with no such task as it is. Run `leverage:verify_log` after the
upgrade to see that the log passes.

### If the server folder was lost

The database passwords and `SECRET_KEY_BASE` live only in
`<support folder>/server/.env`, and PostgreSQL keeps the owner role's
password it was made with. When that file, or the whole support folder, is
gone while the volume is not, the app finds the volume
(`docker volume inspect leverage-app_db-data`), writes nothing, starts
nothing, and says that the database needs its password back. The log is
then still in the volume, and may be its only copy if the backups folder
went with the support folder: do not remove the volume to get the app
going again.

First check whether the workspace was moved. If `server/.env` is an empty
folder, or `server/MOVED-TO-NATIVE.txt` or `runtime-cutover/state.json`
exists, it was fenced for a runtime handoff. Do not follow the steps below.
A new password would reopen an outdated copy beside the moved workspace.
Use the native workspace, or, before handoff, its **Reopen Beta** or
`cutover cancel` (see
[Preparing an installed beta workspace for a candidate runtime](#preparing-an-installed-beta-workspace-for-a-candidate-runtime)).

Put the old `server/.env` back from a copy of the Mac, if there is one,
and choose Try again. Otherwise give the owner role a new password through
the database container, which still runs, and keep that password in a new
`.env`:

```bash
support="$HOME/Library/Application Support/leverage"
password=$(openssl rand -hex 16)
docker start leverage-app-db-1        # if it is not running
docker exec leverage-app-db-1 psql -U leverage -d postgres \
  -c "ALTER ROLE leverage PASSWORD '$password'"
mkdir -p -m 700 "$support/server"
(umask 077 && printf 'POSTGRES_PASSWORD=%s\n' "$password" > "$support/server/.env")
```

Then choose Try again. The app keeps that password and makes the others
again; the API's own role, `leverage_api`, gets its new password from
`db:grants` when the server starts. These steps have not been run against
an owner's installation.

Each time the server starts, after the database is prepared,
`bin/rails leverage:install_shipped_rules` writes the missing shipped rules
in each workspace. On upgrade it also moves an unchanged
"Every task needs specific details" rule from its previous shipped default
to the new default. The upgrade preserves the rule's switch setting and
any owner edits. See [Shipped rules](PRD.md#shipped-rules). The command
prints one line per workspace it changed. The rules are part of every
briefing, so an agent whose briefing changed is told at its next call
and reads it again. Then `bin/rails leverage:install_imaginarium_project`
creates the Imaginarium project of any workspace that has none, once, and
prints one line per workspace it wrote.
`bin/rails leverage:install_default_views` then installs the three saved
views for workspaces created before the Views upgrade. The workspace keeps
an installation timestamp after the owner renames or removes a view, so
later starts preserve those edits. New workspaces get the same views during
sign-up.

## Publishing an Imaginarium catalog

The API installs revision 1 from
[`api/db/imaginarium_catalog.json`](../api/db/imaginarium_catalog.json) when
it prepares a fresh or existing database. Keep that file as the initial
snapshot. With the Mac app running, use its Compose project to export the
current catalog and save the changes in a new JSON file. The commands
below use the default support directory and Compose project.

```bash
server="$HOME/Library/Application Support/leverage/server"
dc() { docker compose --project-directory "$server" -f "$server/compose.yaml" -p leverage-app "$@"; }
dc run --rm -T --no-deps api bin/rails runner \
  'puts JSON.pretty_generate(ImaginariumCatalog.latest.document)' > catalog.json
```

Set `version` to a higher integer. Edit `entries` to change a prompt or
description, append an option, or remove one from the gallery. Keep an
existing entry's `id` for revisions of the same option. An entry's `image`
is a JPEG encoded as a single base64 string. A cover can be at most 256 KiB
decoded and 2,048 pixels per side. Replace that string to update the cover.
The command validates the full snapshot before publication. The JSON file
can be at most 8 MiB.

```bash
dc run --rm -T --no-deps \
  -v "$PWD/catalog.json:/tmp/catalog.json:ro" api \
  bin/rails 'leverage:publish_imaginarium_catalog[/tmp/catalog.json]'
```

For a server started from this repository, run the same commands from
that checkout with `docker compose` in place of `dc`. Both commands
target the selected Compose database. Reopen the Imaginarium tab to load
the revision. The command uses the database owner
role, and the serving API role has read access. A repeated publication
of identical data is safe. To undo a publication, publish the previous
content with a higher version. The database retains earlier revisions for
open Try it sheets, and existing tasks retain their saved text.

## Backups and restore

How the backup and the restore are built is
[ADR 0010](adr/0010-daily-backup-and-restore.md).

- **What runs.** The `backup` service starts once the API is healthy and
  looks every 15 minutes. When no dump is newer than `BACKUP_EVERY_HOURS`
  (24) it writes `leverage-<UTC time>.dump` (`pg_dump`, custom format) into
  the folder mounted at `/backups`, mode 0600, and records it in the
  `backup_runs` table. While the database holds no workspace (a new one,
  before the owner signs up, or one whose volume was lost) it makes no dump,
  says so once in its log ("The database holds no workspace yet"), and
  looks again every 30 seconds, so the first dump follows the owner's
  sign-up within a minute.
- **A dump now.** `docker compose exec backup bin/backup --once` (for the
  app: `dc exec backup bin/backup --once`, with `dc` as under
  [Restoring](#restoring)) makes one dump at once, prints its file name and
  exits non-zero if it failed. The file is named
  `leverage-<UTC time>-once.dump` and has a `backup_runs` row like any dump.
  It never prunes and does not make the daily backup wait, nor count for
  the daily backup's health line.
- **Where.** For the app, `<support folder>/backups`, which the app makes
  with mode 0700 and names in `LEVERAGE_BACKUP_DIR` in its server folder's
  `.env`. For a server started from the repository, the folder in
  `LEVERAGE_BACKUP_DIR` (`./backups` in `.env.example`, git-ignored). A
  dump (`*.dump`, `*.dump.partial`) is git-ignored by its name wherever
  in the checkout it is written.
- **How many.** The newest `BACKUP_KEEP` (14) dumps that `backup_runs`
  names, daily and one-off (`-once` before the extension) alike, are kept;
  the daily backup deletes older ones with their row. A file in the folder
  that no `backup_runs` row names is never deleted, so a dump copied in by
  hand or a `before-upgrade-*.dump` stays. A dump is written to a temporary
  `*.dump.partial` file and published under its name only when finished,
  and never overwrites a file of that name: that backup fails and is tried
  at the next look.
- **What is in a dump.** The whole database: the owner's email and
  password digest, account names, every task's text and the event log. No
  provider secret is in it: Leverage stores none. Keep copies private.
- **Is it running.** The health line at the foot of the app's left pane
  says "The daily backup is late" when the newest dump is older than 26
  hours, or when there is none an hour after the workspace was made. A
  one-off dump counts for neither.
  `docker compose -p leverage-app logs backup` shows each dump.
- **On Linux.** The image runs as uid 1000, which must be able to write the
  folder; Docker on the Mac allows it whatever the folder's owner. On a
  Linux host make the folder that user's first:

  ```bash
  mkdir -p /srv/leverage/backups && sudo chown 1000:1000 /srv/leverage/backups && chmod 0700 /srv/leverage/backups
  ```

  The scripts in this repository make theirs with mode 1777 instead (any
  user may write, only a file's owner may rename or remove it) and
  read a dump only from inside a container. A Linux host has run this only
  in CI's `e2e` job.

### Restoring

A restore is the maintainer's command, in a terminal; there is no restore
in the app. `bin/restore` runs in the `backup` service, which has the
folder and the database's owner role. It refuses to replace a database
whose log holds an event unless given `--replace`; otherwise it checks
that `pg_restore` can read the dump, restores it into a new database
beside the one it replaces (`<name>_restore_staging_<hex>`), runs there the
migrations the dump has not seen, gives the database
roles their rights again (`db:grants`) and runs the replay test
(`leverage:verify_log`) there. Only then, in one transaction, does it
rename the database to `<name>_before_restore_<hex>` and give the new one
its name, so a database has the name at every moment; after that commits
it marks the set-aside copy as the copy of a confirmed swap and drops it.
A dump made before the migration that rebuilt the
steps of Imaginarium ideas (see
[Where the log is](#where-the-log-is-and-what-destroys-it)) has the same
repair in the new database, before the replay test; a later dump is tested
as it is. A dump that cannot be restored, or whose log fails
the replay test, or a rename that fails, leaves the database as it was and
removes the new one. When the rename fails because a session is still
connected to the database, the message says so: stop the API, the sweep
and the backup, and run it again. When the swap's connection fails, as
when the reply to its COMMIT is lost, `bin/restore` waits a few seconds
at most for the swap's server session to end, then looks for the
set-aside copy (or, when there was no database, for the restored one
under the name): if it is there, the swap committed and the restore
finishes. If the server cannot be reached to look, the message says the
outcome is unknown and names the copies. The next `bin/restore` drops a
staging copy that is still there but keeps a set-aside one; check which
database has the name before dropping any copy by hand. A set-aside copy that cannot be dropped
leaves the restore done: the message names the copy. The next
`bin/restore` drops it when its mark was written; when the mark could
not be written either, the message says to drop the copy by hand. This way of making the last step is
[ADR 0038](adr/0038-swap-the-restored-database-in-by-rename.md), proposed
and waiting for the owner.

A `bin/restore` that was stopped part way, killed or by a crash, leaves a
copy beside the database, and the next one clears them up before
anything else and says what it did, also in the message of a restore it
then refuses. With no database under the name, the one set-aside copy
takes the name back; when there are several, it stops, renames none and
names them, to rename the one to keep by hand. Then marked set-aside
copies, of a swap known to have finished, and staging copies, of a
restore that never did, are dropped. An unmarked set-aside copy, of a
restore whose outcome was unknown, of one killed before the mark, or left
by a build before the mark, is kept, and every `bin/restore` names it
until it is dropped by hand. `--stage-runtime` skips this
clean-up. A copy that refuses connections, which is a held runtime
stage, is never dropped. A copy named `<name>_restoring_<hex>`, the
staging name of earlier builds, may be the only one left, because those
builds dropped the database before the rename. It is dropped only when
the database under the name exists, nothing is connected to the copy, and
for each of its workspaces the database holds the same events up to the
copy's last one. Only the events are compared. The comparisons stop after
a minute, and a copy not compared by then is kept for the next run.
Otherwise every run names it, with the reason, until it is dropped by
hand. Each start of a workspace that already has a database first drops
those earlier copies, on the same terms, and writes each line to its log:
builds up to v0.1.0-beta.9 had no `dropdb` there and left the staging
copy of every upgrade beside the database. The start leaves every other
copy to `bin/restore`. Copies are dropped through `psql`, which the native
workspace ships.

A dump carries the schema of the version that made it. One made by an
earlier version is therefore brought to this version's schema in the new
database before the replay test, so the dumps kept from before an upgrade
stay restorable with the same command; a migration that fails there is a
failed step like any other. A dump made by a later version than the image
that runs `bin/restore` is refused, with a message that says so: restore
it with that version.

The restore also sets the transaction id kept with every restored event
(`events.xact_id`) to 0. That id is how the database knows that a task's
state changed in a transaction that wrote an event, and it means nothing
outside the cluster that issued it: a new cluster issues the same numbers
again. Every other column of the log is restored as it was. It exits 0 only when every
step passed, 1 when it refused or a step failed (its message says which),
and 2 when it was called wrongly.

For a server started from the repository, with the dump's file name from
the backups folder:

```bash
docker compose stop api sweep backup
docker compose run --rm --no-deps backup bin/restore /backups/<file> --replace
docker compose up -d
```

Leave out `--replace` when the database is new or empty, as after its
volume was lost; then start `db` alone first (`docker compose up -d db`).
`scripts/restore_drill.sh` runs exactly that case: a log, a dump, the
volume removed, the restore into the new, empty cluster, and the same
count, highest position and checksum of the events afterwards. It then
removes the volume again, starts every service on the empty cluster as
the app does, checks that the backup made no dump of it, and restores the
same dump again. Last it makes the database again at the schema before the
newest migration: it runs every migration but the newest on a database it
has just created, with `db/structure.sql` moved aside in that container.
With the file in place, `db:migrate VERSION=<the one before>` on a new
database loads it, newest migration included, and then runs the newest
migration's `down`, so the drill would need that migration to be
reversible and would test nothing where it is not. It fills the database
with the same seeded walk there, makes a dump, and migrates the database
forward in place; then it restores that dump over it. Without `--replace`
the restore must refuse with its message and leave the dump's own
`backup_runs` row in place (the row is written after the dump, so the dump
never holds it); with `--replace` that row must be gone, proving the live
database was replaced and not merely migrated, and the restored database
must record the newest migration and hold the same events, which replay.
The log of the earlier steps is never rolled back: an end-to-end log can
hold rows that an earlier schema rejects. The walk is today's code run
against the earlier schema, not an earlier build's, so a migration that
today's walk cannot do without fails the drill at that step, by name. The
drill does not run the packaged `prepare_public_upgrade!`, which needs a
public build's release permit. It runs on a project of its own and removes it; its
`--from-project` option, for the end-to-end runs, takes only a project
whose name starts with `leverage-e2e-`, never the owner's or the app's.

For the app, the same three lines run on the app's own files, and which
files depends on the installation. A command given another installation's
folder, project or backup folder stops, or replaces, that workspace's
database, or fills this one from that one's dump. So name the installation
first, in the terminal you will use, and read what it prints before any
other command:

```bash
support="$HOME/Library/Application Support/leverage"  # or this installation's LEVERAGE_SUPPORT_DIR, with no slash at its end
server="$support/server"
project=$(docker ps -a --filter "label=com.docker.compose.project.config_files=$server/compose.yaml" --format '{{.Label "com.docker.compose.project"}}' | sort -u)
clean=(env -u API_IMAGE_TAG -u POSTGRES_USER -u POSTGRES_PASSWORD -u LEVERAGE_API_DB_PASSWORD -u SECRET_KEY_BASE -u API_PORT -u BACKUP_KEEP -u BACKUP_EVERY_HOURS -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME "LEVERAGE_BACKUP_DIR=$support/backups")
dc() { "${clean[@]}" docker compose --project-directory "$server" -f "$server/compose.yaml" -p "${project:?no Compose project is named}" "$@"; }
echo "server folder: $server"
echo "Compose project: $project"
docker volume inspect --format 'database volume: {{.Name}}' "${project}_db-data"
dc config | grep -B1 'target: /backups'
dc ps -a
```

The project is not typed: it is read from Docker, as the project of the
containers that were made from this server folder's compose file. `dc`
does not trust the terminal's environment either. Compose lets an exported
variable take the place of the same name in `.env`, so an exported
`LEVERAGE_BACKUP_DIR` would mount another folder at `/backups`, and with
it another workspace's dumps; `dc` sets that variable to this support
folder's `backups` and removes the others `.env` defines. Go on only when
the lines print one project name, that project's database volume, a
`source:` line that is the `backups` folder of the same support folder
(the folder a container will really mount), and the `db`, `api`, `sweep`
and `backup` containers of that project.

When two names are printed, stop: two projects were started from one
folder, and which one holds the workspace has to be found first. When no
name is printed, Docker holds no container made from this folder. Do not
open the app to make them again: a newer build migrates the database when
it opens. Give the project the name the app would
(`ServerSupervisor.Configuration.composeProject`), and run the last four
lines again:

- the value of `LEVERAGE_COMPOSE_PROJECT`, when this installation's app is
  started with one;
- else `leverage-app`, for the standard support folder;
- else `leverage-app-<suffix>`: eight hex digits, the FNV-1a hash of the
  support folder's path folded to 32 bits. For a path of ASCII characters:

  ```bash
  project=leverage-app-$(bash -c 'h=$((0xcbf29ce484222325)); for b in $(printf %s "$1" | od -An -v -tu1); do h=$(( (h ^ b) * 0x100000001b3 )); done; printf "%08x" $(( (h ^ (h >> 32)) & 0xffffffff ))' _ "$support")
  ```

A name found this way is right only if the `database volume:` line then
prints `<project>_db-data`; when Docker has no such volume, the name is
wrong or the database is gone, and nothing below applies. These lines only
read. `dc`, `clean`, `$support`, `$server` and `$project` are used under
these names in the rest of this guide.

Then quit `Leverage.app`, so that it does not start the services again.
Before the restore, check that the dump is of this workspace: the two
commands must print the same ID.

```bash
dc exec -T db sh -c 'psql -U "$POSTGRES_USER" -d leverage_production -AtX -c "SELECT id FROM workspaces"'
dc run --rm --no-deps --entrypoint "" backup pg_restore --data-only --table=workspaces -f - /backups/<file> | grep -E -o '^[0-9a-f]{8}-[0-9a-f-]{27}'
```

**A restore ends every Leverage token in the dump.** A dump holds every
owner session, agent token and helper token as it was, and nothing in it
tells which were ended after it was made: an owner who signed out, an agent
removed or given a new token, a helper started again. So `bin/restore`
ends them all in the new database, before the replay test (question 47 in
[IMPLEMENTATION.md](IMPLEMENTATION.md#questions-for-the-owner)): it
deletes every owner session, as Sign out does, in a public build and a
source build alike; it clears every agent's token, as Remove does; it
marks no agent as wanted running and clears any automatic restart the dump
had queued or scheduled (the request's row and the count of attempts
stay); and it gives the helper a token nobody holds. None of this writes
an event, and none of these columns is rebuilt from the log, so the log is
restored as it was and replays. The owner's binding to a hosted account is
kept with the owner, not in a session.

**A restore with an earlier image ends fewer tokens.** The `bin/restore`
of an image built before this change, as in
[Rolling back](#rolling-back), deletes only the sessions that have an
expiry, which are a public build's, and keeps every agent's token and
start. Then an agent removed after the dump has its token accepted again
from the moment the API runs, and an agent the app runs that was marked as
wanted running is started again when the owner signs in. So for such a
restore, before the restore and while the database in use still holds
them, list the agents removed since the dump (the dump's file name carries
its UTC time) and keep their IDs:

```bash
dc exec -T db sh -c 'psql -U "$POSTGRES_USER" -d leverage_production -AtX -c "SELECT id, name, removed_at FROM seats WHERE removed_at IS NOT NULL ORDER BY removed_at"'
```

Then restore, and start only `db`:

```bash
dc stop api sweep backup
dc run --rm --no-deps backup bin/restore /backups/<file> --replace
dc up -d db
```

The API and the sweep stay stopped until the steps below are done. With
only `db` running, write down the unfinished tasks delegated to an agent
that connects on its own. Such an agent has no token after the restore and
is removed and connected again, and its removal clears its delegation from
every unfinished task, so a task that was reserved for it would be open to
any builder:

```bash
dc exec -T db sh -c 'psql -U "$POSTGRES_USER" -d leverage_production -AtX -c "SELECT t.id, t.title, s.name FROM tasks t JOIN seats s ON s.id = t.delegate_seat_id WHERE s.credential_id IS NULL AND s.removed_at IS NULL AND t.state NOT IN ('"'"'done'"'"', '"'"'cancelled'"'"') ORDER BY s.name"'
```

For a restore with an earlier image, also do this now, still with only
`db` running:

- **A source build.** The command the roster's Remove runs can be applied
  from a console, once for each ID listed before the restore. It goes
  through the transition function, so the removal is in the log like any
  other:

  ```bash
  dc run --rm --no-deps -e SEAT=<id> backup bin/rails runner '
  seat = Seat.find(ENV.fetch("SEAT"))
  owner = User.find_by!(workspace_id: seat.workspace_id)
  outcome = Leverage::Transitions.apply(Leverage::Transitions::Request.new(
    command: "remove_seat", workspace_id: seat.workspace_id, caller_kind: "owner", caller_id: owner.id,
    key: "by-hand-#{SecureRandom.hex(8)}", request_hash: SecureRandom.hex(32), params: { "id" => seat.id }))
  puts "#{seat.name}: #{outcome.outcome}"'
  ```

  It must print the agent's name and `completed`. This was run in a
  container against a seeded log, which replayed afterwards; it has never
  been run on an installation. Then end the owner sessions without an
  expiry, which a source build's sign-in makes and the earlier restore
  keeps; the owner signs in again with the workspace's password:

  ```bash
  dc run --rm --no-deps backup bin/rails runner 'puts Session.where(expires_at: nil).delete_all'
  ```

  Sign out deletes the same rows the same way, and writes no event. The
  line was run in a container, on a database that held no such session;
  it has never been run on an installation.
- **A public build.** That console call has not been tried on a public
  build, whose commands also need the hosted workspace's lease, and no
  other way exists. Keep every agent's own client stopped, open the app,
  and remove those agents in the roster at once. An agent the app runs may
  have been started by then.

Then start the rest:

```bash
dc up -d
```

The lookup of the project was checked against the containers of a running
installation of the app, and the suffix line against the app's own
function for two paths. The restore lines have not been run against an
owner's installation; the drill runs the repository's form, and the
delegation query was run only on a test database.

**Afterwards, the owner** opens the app and signs in again, with the
workspace's password in a source build or through the hosted sign-in in a
public build. The app issues the helper a new token. No agent is started
by itself, and the order matters:

1. An agent removed after the dump is in the roster again, with no token,
   and nothing starts it: the owner removes it again.
2. Each agent that connects on its own has no token: the owner removes it
   and connects it again, which gives it a new landing prompt. Before
   giving the prompt to the agent, the owner delegates to the new agent
   the tasks written down above for the one it replaces.
3. Only then, in Agents, the owner starts each agent the app runs that
   should run again. Started earlier, a builder could claim a task whose
   delegation step 2 cleared.

An agent connected after the dump is not in the roster and has to be
connected again. In Credentials the owner runs Verify all and chooses Sign
in again for any login that needs it. A provider token missing from this
Mac needs to be removed and added again. The log holds nothing written
after the dump. The app finds by itself that the Needs you cursor it keeps
(`<support folder>/inbox-cursor`) is of the log before the restore, starts
it again, and announces every open item once more. The health line's last
backup time, and which dumps pruning may delete, come from the restored
database's `backup_runs`: they know only the dumps made before the dump
that was restored, so dumps made after it are kept until removed by hand.

**What a restore does to the credentials saved on this Mac.** A dump holds
no provider secret, so a credential the restored database lists works only
if its token or sign-in is still on this Mac. Two things can delete one
when the helper next starts.

- **Removals still pending.** A Remove whose cleanup has not finished
  leaves the credential's ID in `<support folder>/pending-removals/`. The
  app sends each to the helper when the helper starts, and the helper
  then deletes that credential's saved token and its settings folder,
  whether or not the restored database lists the credential again. The
  tagged betas do this too, `v0.1.0-beta.4` and before included. Look
  before the restore:

  ```bash
  ls "$support/pending-removals"
  ```

  A credential named there has to be added, or signed in, again after the
  restore.
- **The start-up sweep** (pull request #158: the public builds from
  `v0.1.0-beta.5` on). A helper that has it deletes, when it starts, every
  saved token in the Keychain and every settings folder under
  `<support folder>/accounts/` that is marked with this workspace and
  whose credential the restored database does not list, provided the
  database lists at least one (a settings folder is also deleted when the
  database names its login as discarded). So a credential added after the
  dump loses its secret and its sign-in on this Mac, and has to be added,
  or signed in, again, even if a later dump that lists it is restored
  afterwards. The same helper marks an unmarked token or folder of a
  credential the database does list. A helper of `v0.1.0-beta.4` or
  before has no sweep and keeps no marks: apart from pending removals, the
  token or folder of a credential added after the dump stays on this Mac,
  though Credentials no longer lists it.

Under either helper, a token or folder with no workspace mark, or marked
with another workspace, stays. Never delete an item because it is marked
with another workspace: a second installation on this Mac shares the
Keychain, and that item is its working credential. A leftover does no
harm beyond the secret staying on this Mac, and a helper with the sweep
deletes the ones marked with this workspace when it next starts. To remove
one by hand, first confirm that it is an orphan. Its Keychain account
(service `leverage API token`), or its folder's name under
`<support folder>/accounts/`, is a credential ID. Name each installation
on this Mac in turn, as above, and list what its database holds:

```bash
dc exec -T db sh -c 'psql -U "$POSTGRES_USER" -d leverage_production -AtX -c "SELECT workspace_id, id, name FROM credentials ORDER BY id"'
```

Only an ID that no installation lists is an orphan; delete that item in
Keychain Access, or that folder in the Finder. The workspace mark is the
Keychain item's comment and, for a folder, its `.leverage-workspace` file;
reading a mark in Keychain Access has not been checked on an installation.

## Staging a runtime change in a developer rehearsal

The installed beta has
no automatic cutover. Use a separate disposable cluster and backup
folder for each direction. Keep the original volume, its backup files
and environment intact. Stop the writers and compare the final dump's
workspace ID, event count and highest sequence with the source while its
writers are stopped. During the beta.6 rehearsal the original database
password was held separately, so the released app refused to start it.

Start only PostgreSQL in the fresh destination. The backup service and
the runtime that will open the database must use the same build and
migration set. Set the backup service's `DATABASE_URL` to its connection
in this new cluster, with the destination database name as the URL path.
The standard production name is `leverage_production`. Verify that name
is unused before running `bin/restore /backups/<file> --stage-runtime`.
The command validates a temporary copy and publishes it by rename. It
runs there the migrations a dump of an earlier build lacks, and refuses
a dump that names a migration the build does not have or lacks one of
its earlier migrations.
If another database takes the name, inspect both copies and keep the
runtime stopped. On success check the event sequence and run
`bin/rails leverage:verify_log` using the opening runtime's configuration.
Start its daily backup in the new folder and verify the first dump.

For a developer Compose recovery project, set `recovery_dir` to a fresh
project directory with its own Compose file, environment and backup
folder. Set `recovery_project` to a new project name and `dump_name` to
the verified backup in that folder. Select a supporting same-schema
image in the recovery environment. With the standard `POSTGRES_USER`
of `leverage`, PostgreSQL creates the `leverage` database at first start.
The stock Compose file supplies a database URL without a path or query.
The example below appends the database name once and runs both commands
with that exact connection. Leave the API stopped so
`leverage_production` stays unused. If that name
already exists, choose a fresh recovery project and volume.

```bash
recovery() {
  docker compose --project-directory "$recovery_dir" -f "$recovery_dir/compose.yaml" \
    -p "$recovery_project" "$@"
}
recovery up -d --wait db
recovery run --rm --no-deps backup sh -ec '
  export DATABASE_URL="${DATABASE_URL%/}/leverage_production"
  bin/restore "$1" --stage-runtime
  exec bin/rails leverage:verify_log
' sh "/backups/$dump_name"
```

For the reverse rehearsal, stop guest writers, take a fresh target dump,
and repeat in a dedicated recovery Compose project with a new volume.
Only the recovery project opens that restored database. The original
beta project stays fenced. The [beta.6 data rehearsal](beta-setup/runtime-evaluation.md#signed-beta6-migration-and-reverse-restore-december-4-2026)
used the released image's stock restore. Beta.6 predates the staging flag.

## Preparing an installed beta workspace for a candidate runtime

This operator procedure requires the source checkout and Python on the
Mac. Keep the installed beta's original Docker engine and volume available
through cancellation or handoff. Quit the installed app. Start only
PostgreSQL on the destination, with a new volume and separate backup
folder. Set the candidate restore service's explicit, unused database
name as in the staging procedure above. Obtain its profile and save the
output as `target.json` on the Mac.

```bash
bin/restore --target-profile
```

The profile names the cluster, database and build, and the build's
migrations with their fingerprint, which this procedure requires the
source to match. Use the original support folder and Compose project.
The standard installation uses the values below.

```bash
support="$HOME/Library/Application Support/leverage"
project=leverage-app
cutover() {
  python3 -I scripts/beta_runtime_cutover.py "$@" --support "$support" --project "$project"
}
cutover prepare --target-profile target.json
```

Prepare takes the app's lock and checks the local engine, project,
mounted volume, connected containers, installed images and source schema
before stopping writers. For a beta.6 workspace and a 43-migration
candidate, open beta.7 normally to verify its pre-upgrade backup and
migrate the original volume first. After stopping the writers, the
command runs replay and audit and makes a PostgreSQL custom dump. It
checks each workspace's event count and last sequence. It parks the
original environment in the private `runtime-cutover` folder and leaves
a directory at `server/.env`. Older beta apps report missing database
passwords. Leave the fence in place. The source command removes the
database container and retains the volume and all existing backups.

After an interruption, repeat `prepare` with the same profile before
opening the beta. A source that could have reopened requires a fresh
export. If Docker is unavailable, restart the original engine and retry.
A dated backup permits read-only inspection. Keep the operator journal,
`source.dump` and the parked `original.env` in place. Before handoff,
`cutover cancel` restores the environment. The old beta can then reopen
its original volume. A cancelled generation cannot enable its target.

Copy **only** `source.dump` and the fenced `state.json` to a read-only
mount for the destination. Keep `original.env` on the Mac. Give the
restore service a separate writable folder to return its receipt.

```bash
bin/restore /migration/source.dump --stage-runtime \
  --source-checkpoint /migration/state.json --stage-receipt /out/receipt.json
```

After replay, audit, digest and watermark checks, the candidate stores a
unique stage ID on the database and closes it to every PostgreSQL
connection before publishing its name. The returned receipt binds the
archive and export generation to this database, cluster and build.
If receipt delivery fails, rerun the same stage to recover the held
database's receipt. Return the receipt to the Mac and run the handoff.

```bash
cutover handoff --stage-receipt receipt.json
```

This rechecks the original source fence, stores the verified destination
and disables cancellation. Copy the **updated** `state.json` to the
destination. The only step that opens the staged database is:

```bash
bin/restore --enable-handoff /migration/state.json
```

A lost handoff or enablement response can be retried with the same
receipt or checkpoint. Once enabled, start the destination services.
After handoff, recover using a fresh export of the target with its
writers stopped and a verified reverse restore on a separate compatible
volume. Preserve all original volumes. The public app performs this
handoff in place; see
[its README](../scripts/runtime-prototype/native/README.md#moving-a-docker-beta-workspace).
No app performs the reverse restore yet.

## Running the server without the app

This is the developer's path, from the repository root. The API and the
database read their settings from a `.env` file at the root, which
[compose.yaml](../compose.yaml) loads. `.env` is git-ignored. Make it
with the script, which copies `.env.example` and gives the two database
passwords and `SECRET_KEY_BASE` random values of its own (mode 0600; it
never writes over a `.env` that is there). The end-to-end scripts run it
too when there is no `.env`:

```bash
python3 -I scripts/make_env.py
docker compose build
docker compose up -d
```

`.env.example` leaves those three values empty, and compose stops with a
message while `POSTGRES_PASSWORD` or `SECRET_KEY_BASE` is empty, so a
copy of the example alone starts nothing and no server runs on a password
published in this repository. That matters most on a Linux host shared
with other users, where the database container's address can be reached
from the host; on the Mac the database publishes no port. The passwords
are set when the database volume is first made: changing
`POSTGRES_PASSWORD` in `.env` afterwards does not change the role's
password and stops the API from connecting.

`up` starts four services: `db`, `api` (it prepares the database first),
`sweep`, which applies due timers every 15 seconds and purges command keys
older than 7 days once an hour
([ADR 0007](adr/0007-sweep-service-and-database-login-role.md)), and
`backup`, the daily dump ([Backups and restore](#backups-and-restore)).

| Variable | Used by | Required | What it does |
| --- | --- | --- | --- |
| `POSTGRES_USER` | db, api, sweep | Yes | The PostgreSQL user, the database's owner role. compose stops with a message when it is unset. |
| `POSTGRES_PASSWORD` | db, api, sweep | Yes | That user's password. Letters, digits and dashes only, because it is put into `DATABASE_URL`. compose stops with a message when it is empty. |
| `LEVERAGE_API_DB_PASSWORD` | api, sweep | No | The password of `leverage_api`, the login role the server and the sweep connect as; it cannot change the event log. Letters, digits and dashes only. Empty: they connect as `POSTGRES_USER`. |
| `SECRET_KEY_BASE` | api, sweep | Yes | Rails does not start in production without it. Leverage signs nothing with it: its tokens are random values whose SHA-256 digests the database keeps, so changing it ends no owner session, seat token or helper token ([ADR 0006](adr/0006-owner-sign-in-and-tokens.md) says what ends each). compose stops with a message when it is empty. To make one by hand: `openssl rand -hex 64`. |
| `RAILS_ASSUME_SSL` | api, sweep | No, default `true` | Set `false` while the API is served over plain HTTP on the Mac. |
| `RAILS_FORCE_SSL` | api, sweep | No, default `true` | Set `false` while the API is served over plain HTTP on the Mac. |
| `API_PORT` | compose | No, default `3000` | The port on `127.0.0.1` where the API answers. |
| `API_IMAGE_TAG` | compose | No, default `local` | The tag of the image `leverage-api:<tag>`. |
| `RAILS_MAX_THREADS` | api | No, default `64` | Puma's threads. |
| `DB_POOL` | api | No, default `32` | The database connections those threads share. |
| `LEVERAGE_BACKUP_DIR` | compose | No, default `./backups` | The folder on the host the `backup` service writes its dumps into, mounted at `/backups`. |
| `BACKUP_KEEP` | backup | No, default `14` | How many dumps are kept. |
| `BACKUP_EVERY_HOURS` | backup | No, default `24` | How old the newest dump may be before the next is made. |

compose sets `DATABASE_URL` from the user and password (the owner role, for
migrations, tests and every other command) and `API_DATABASE_URL` from
`LEVERAGE_API_DB_PASSWORD`; `api/bin/docker-entrypoint` puts the second in
place of the first for the server and the sweep only. Each Rails environment
adds its own database name (`leverage_production` for the server,
`leverage_test` for the tests).

`compose.test.yaml` is for automated runs only. Used together with
`compose.yaml`, it lets Docker pick a free port for the API:

```bash
docker compose -f compose.yaml -f compose.test.yaml up -d db api
docker compose -f compose.yaml -f compose.test.yaml port api 3000
```

The Mac-side programs read their settings from their environment; each name
is in `mac/Sources/LeverageKit/EnvironmentKeys.swift`. The ones a person
sets:

| Variable | Read by | What it does |
| --- | --- | --- |
| `LEVERAGE_API_URL` | helper, runner, tests | The API's address, default `http://127.0.0.1:3000`. A value that is not an `http` or `https` URL with a host is ignored. |
| `LEVERAGE_SUPPORT_DIR` | app, helper | Replaces `~/Library/Application Support/leverage`. Any other folder gets a compose project `leverage-app-<suffix>` and Keychain accounts `owner-session-<suffix>` and `owner-device-token-<suffix>` of its own, eight hex digits drawn from the folder's path, so that it never takes over the owner's server, session or device token. |
| `LEVERAGE_COMPOSE_PROJECT` | app | The compose project, in place of `leverage-app` or `leverage-app-<suffix>`. |
| `LEVERAGE_UPDATE_CHECK` | source app | `off` disables optional Mac update checks, as in the isolated app smoke test. Public builds always check their release status. |
| `LEVERAGE_SESSION_STORE` | app | `memory` keeps the owner's session and device token out of the Keychain. |
| `LEVERAGE_TOOL_DIR` | helper | When set, the only folder searched for providers' tools (the stand-ins in tests). |
| `LEVERAGE_ONLY` | `mac/Package.swift` | Builds one lane of the package: `kit`, `runner`, `helper`, `services`, `app`, `mcp` or `e2e`. |
| `LEVERAGE_TEST_PATIENCE` | Mac tests | A multiplier, at least 1 (default 1), for the tests' waits and the ceilings handed to the code under test; CI sets 4 on its slow macOS runner. |
| `LEVERAGE_NOTIFICATIONS` | app | `off` keeps the app from asking for or posting a notification; `scripts/smoke_app.sh` sets it. A notification is posted only by the app opened as `Leverage.app`. |
| `LEVERAGE_E2E`, `LEVERAGE_E2E_DIR` | end-to-end tests | Switch the end-to-end tests on (`1` for the core loop's, `handoff` for the nine interrupted runs, `rule_checks` for the eleven rule-check runs, `questions_approvals` for the eight questions-and-approvals runs, `credentials` for the three Credentials cases), and the folder each test keeps its files in; `scripts/e2e_core_loop.sh`, `scripts/e2e_handoff.sh`, `scripts/e2e_rule_checks.sh`, `scripts/e2e_questions_approvals.sh` and `scripts/e2e_credentials.sh` set both. |
| `LEVERAGE_E2E_HANDOFF_CAPTURE` | app tests | The capture folder of one handoff run, which `scripts/render_handoff_captures.sh` names so that `HandoffCaptureRenderTests` shows the run's reads with the app's own code; unset, those tests do not run. |
| `LEVERAGE_E2E_CAPTURES` | `scripts/e2e_handoff.sh` | A folder each capture-keeping handoff run's capture is copied into, one folder per test; CI sets it and uploads the folder for its macOS job. |
| `LEVERAGE_EVAL`, `LEVERAGE_EVAL_REAL` | `LeverageRunner eval`, `scripts/eval_rule.sh` | The eval suite's name, without which neither runs, and `1` for a run on the real tools, which only the maintainer sets, by hand ([Eval suites and real checks](#eval-suites-and-real-checks)). |

The helper's and a seat's tokens, and the run's inputs (among them
`LEVERAGE_CREDENTIAL_ID`, the account the run is on, and
`LEVERAGE_CONTINUE_TASK_ID` or `LEVERAGE_CONTINUE_REVIEW_ID`, the work it
continues), are set by the app and the helper for seats the app runs.
For seats that connect through MCP, the client passes the seat token from
its settings. Secrets stay out of this repository.

## Environments

One environment exists: the owner's Mac, as decided in
[ADR 0001](adr/0001-rails-api-postgresql-and-a-mac-client.md) (decisions 8
and 9). The API runs in production mode in a Docker container built from
`api/Dockerfile`, next to the sweep, the backup and a PostgreSQL container, and answers
only on `127.0.0.1`, over plain HTTP. The app's database is the volume
`leverage-app_db-data`; a server started from the repository uses
`leverage_db-data`.

CI runs the same containers with a `.env` made by `scripts/make_env.py`,
and, on every push to `main`, the whole loop with stand-in tools on
Linux; see `.github/workflows/ci.yml`.

No move to a server the owner controls is planned; this section changes
if one is.

### The Wait tag switch

Wait tags (FR-222) have a switch of their own in the API,
`LEVERAGE_WAIT_TAGS_ENABLED`, off unless it is exactly `true`. The app, the
owner's calls and an agent's calls cannot set it; the API reads it from its
environment. While it is off the task page reports that
Wait tags are not offered, so the Mac shows no Wait kind, and the API
refuses a new Wait tag, or a change to Wait, with `invalid_state`. Turning
it off releases no task: Wait tags already open keep their tasks waiting
until they resolve or the owner resolves or removes them. A source build
turns it on in `.env`, which the API container reads through `env_file`;
`compose.yaml` and the values in `.env.example` never set it. The public
app's native workspace (`scripts/runtime-prototype/native/runtime.rb`)
starts the API with an environment of its own that never sets it, so Wait
tags stay off in every public build until a release sets it.

## Verifying a deployment

For the app: the health line at the foot of the window's left pane says
"System is running". For a server started from the repository:

```bash
docker compose ps
curl -s http://127.0.0.1:3000/v1/health
```

`docker compose ps` shows the four containers up, the database and the API
`healthy`, and the API's port bound to `127.0.0.1` only. The health check
answers `{"status":"ok","version":"0.1.0"}`; use the port in `API_PORT` if
you changed it. `docker compose exec -T api bin/rails leverage:verify_log`
replays the log of every workspace against the tables and prints one line
per workspace, and `docker compose exec -T api bin/rails
leverage:recovery_times` prints how long each interrupted run took to get
back to work. It compares intervals with the workspace's recovery time
ceiling when set. `CEILING_SECONDS` overrides that value for the command,
and `DEFAULT_CEILING_SECONDS` is the bar only for a workspace with no ceiling.
`docker compose exec -T api
bin/rails leverage:rule_timing` prints each rule's checks: how often it
ran, its queue and run times, the time it held tasks up, its tokens and
reported spend, and how often a check was let through; ids only, no rule's
name or words.

The checks that cover the whole product, from the repository root:

```bash
scripts/e2e_core_loop.sh
scripts/e2e_handoff.sh
scripts/e2e_rule_checks.sh
scripts/e2e_questions_approvals.sh
scripts/e2e_credentials.sh
scripts/restore_drill.sh
scripts/build_app.sh && scripts/smoke_app.sh
```

`scripts/e2e_core_loop.sh` exercises a task with one failed review using
the real helper and runner with stand-in tools. It also tests a
prompt-connected agent that fetches its instructions, takes a task to
Done with a second seat, and gives a second task back when removed. Four
Prompt cases cover reporting a model and effort to the roster, adding a
Ready task as a seat, offering a Ready task only to the seat with Deliver
on, and giving back a Working task when Deliver turns off.
The script checks the log and scans for secrets in its own compose
project, then removes the project.
`scripts/e2e_handoff.sh` runs each case in a compose project of its own.
Six cases exercise a limit or a sign-out mid-task, when work continues on
the next account or waits and continues. The restart case uses stand-in
tool failures to stop the runner, lets the sweep restart it, and follows
all three attempts through the opening of Needs you. It advances the last
two deadlines in its test database. The script checks the log and each
recovery time against a working bar of 900 seconds
(the value of the owner's ceiling, set on 2026-12-08), scans for secrets and the
reply files' text, and runs the restore drill on the last interruption
case's log.
`scripts/e2e_rule_checks.sh` runs eleven tests, each in a compose project of
its own with the shipped defaults and stand-in tools answering the checks.
It covers a task from the form to Done with dedicated roles, a vague task
sent back for details, a custom rule that blocks a submit, a fourth try
that waits for the owner to let it through, the orchestrator stopped and
started again, the provider rule, a reviewer at a limit that never
continues on the builder's provider and one that continues on a third
provider, a drafted contract, and a task from the
form to Done with two General agents, plus two builders giving a task
back until the owner edits it. Each test checks the log, prints
each rule's timing, and scans events and logs for secrets, markers and
the test's task text.
`scripts/e2e_questions_approvals.sh` exercises questions, outward actions,
project budgets and the built MCP server with stand-ins. The app-run
builder case follows a question from a blocked criterion through the
owner's answer to Done. Each of the eight cases runs in its own project
and checks replay, audit and the secret scan.
`scripts/e2e_credentials.sh` runs Add and usage, API tokens, and reorder
and capacity in three separate projects with stand-ins. Each checks replay,
the audit and the secret scan. The reorder case also checks recovery times.
On macOS, `scripts/e2e_workspace_export_erasure.sh` starts an isolated API
and runs the app's export writer before and after deleting a task and a chat
message (FR-136). It checks both files, the surviving task, the chat tombstones
and the event log. A Prompt seat sends a fixed reply over HTTP. The regular
Swift suite builds this case and skips its API run unless the script enables it.
Run `scripts/e2e_workspace_export_erasure.sh --saved-view-refresh` on macOS
to measure how long the app takes to update an open view and its sidebar count
after a label change and after a time-in-state threshold passes without an
event (FR-153). The case uses the normal timer in a workspace of its own.
Run `scripts/e2e_workspace_export_erasure.sh --floor-refresh` on macOS to time
how long the open floor takes to show a committed claim and a seat's
connection boundary (FR-124, FR-050). It is not run in CI.
`scripts/restore_drill.sh` alone fills a project of its own with a seeded
log, dumps it, removes the volume and restores into the new cluster.
`scripts/smoke_app.sh` opens the built app with a support folder and a
compose project of its own (`leverage-smoke-<pid>`), notifications off and tokens in memory,
waits for the server's health and the first dump, checks that sign-up
wrote the eleven shipped rules and that a second start of the server wrote
none again, and removes both.

A developer check with a provider's real tool, never in CI, proves the
runner's command-line flags against a tool already installed and signed in
on the Mac, and nothing else:

```bash
LEVERAGE_REAL_PROVIDER=claude scripts/real_provider_run.sh claude   # or codex, gemini, grok
```

It needs the tool on `PATH`, signed in, and Swift. It builds the runner's
Swift code and sends one short build prompt through the runner's tool
driver in a new empty folder, after the tool's version command and, where
the provider has one, its status command; that spends a little of the
login's quota. Nobody signs in during the check. It prints the outcome and
exits 0 when it passed, 1 when it failed, 2 when it refused to start (`CI`
set, or `LEVERAGE_REAL_PROVIDER` not the provider named), 3 when it was
skipped because the tool is not installed, and 4 when it was skipped
because the tool is not signed in. `--evidence <file>` also writes the
result to a file, and `--timeout` limits the tool run (300 seconds by
default).

### Check a mention's isolated invocation

The maintainer runs this check separately from CI, using the installed
tool and the same account folder the helper uses for that login.

```bash
LEVERAGE_REAL_MENTION_ISOLATION=claude scripts/real_mention_isolation_check.sh \
  claude --tool /absolute/path/to/claude --account-folder /absolute/account/folder
```

Give the provider's id as the switch and the first argument. A tool with
a single login for the Mac uses its ordinary settings and takes no account
folder. The check never signs in. It may spend login quota if it can run a
candidate. `--timeout` limits the prompt to 60 seconds by default.

The check uses the runner's isolated arguments and environment. It starts
in a fresh empty folder and uses a synthetic file, a harmless test write
and command, and a synthetic seat token. The tool's own capability record
must show file, shell and MCP tools, hooks and plugins disabled. An answer
from the model and an unchanged folder alone cannot verify that. Raw tool
output and account data are discarded. A passing result prints the
harness and installed version for the descriptor's evidence record. The
check does not edit the descriptor.

The check exits 0 after a passing audit, 1 on failure, 2 for an invalid
invocation or any CI environment, and 5 when isolation is unverifiable.
On 5 it also says that isolation is not verified and stays best-effort.
On a failed outcome it says that a harness with no restricting flag, such
as Antigravity, is expected to fail, and that the harness stays
best-effort. Every shipping harness runs replies and recommendations under
best-effort isolation, which the owner accepted on 2026-12-03
([ADR 0033](adr/0033-best-effort-isolation-for-app-run-replies.md)): the
check runs that shipping invocation, so it starts the installed tool and
may spend quota. No flag turns off Antigravity's file and shell tools, so
its check may report failed (exit 1) rather than unverifiable, when the
tool changes the folder or reaches a canary. Grok's plan mode answered a
plain prompt in one maintainer run on 2026-12-03 (grok 1.0.100); whether it
turns every tool off is not verified. No shipping harness has an audit of its
tool-issued record, so a run whose canaries hold still returns 5. To verify a
harness, add a harness-specific audit in the runner's test target. Keep
`can_disable_file_and_shell_tools` false until the maintainer has
recorded the passing evidence. CI runs the shell guard's self-test with a fake Swift command
and the Swift runner's mention isolation suite with a stand-in tool. The
maintainer's real diagnostic is skipped in CI.

### Credential reader settings

| Setting | Effect |
| --- | --- |
| `LEVERAGE_TOKEN_STORE=memory` | The helper uses a process-local vault. Smoke and stand-in runs set this. Unbundled developer helpers use memory by default. |
| `LEVERAGE_READ_TIMEOUT_SECONDS` | One usage read's ceiling, from 1 to 15 seconds. Invalid or absent values use 15. |
| `LEVERAGE_PROVIDER_API_BASE` | Test-only provider endpoint on IPv4 loopback. The unbundled helper accepts only marked stand-in tokens through this override. The bundled helper refuses it. A development helper hands the override it accepted to the runner, which validates it again; a bundled program refuses one. |

A developer launch of the app bundle uses `LEVERAGE_TOKEN_STORE=memory`
to exercise the same local channel without storing tokens. The app passes
that setting to its helper. The read timeout and provider endpoint
override are settings for direct helper runs. The app uses the default
timeout and the catalog endpoints. The maintainer's separately guarded
`scripts/capture_reader_reply.py` developer check uses a signed-in tool to
record scrubbed structure outside the repository. Its self-test uses
stand-ins. The evidence for each login is in
[Implementation progress](IMPLEMENTATION.md#credentials-readers-and-recordings).

### Eval suites and real checks

The evals and developer checks below reach a real tool already signed in
on the Mac. Each
is the maintainer's, never runs in CI, refuses to start (exit 2) when `CI`
is set, and runs on a real tool only with its switch set by hand:

```bash
LEVERAGE_EVAL=specific-details LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh specific-details
LEVERAGE_EVAL=approves-actions LEVERAGE_EVAL_REAL=1 scripts/eval_rule.sh approves-actions
LEVERAGE_REAL_MCP=1 LEVERAGE_REAL_PROVIDER=claude scripts/real_mcp_run.sh claude
LEVERAGE_REAL_PROVIDER=claude scripts/real_approval_check.sh claude   # or codex, gemini, grok
LEVERAGE_REAL_PROVIDER=claude scripts/real_rule_check.sh claude   # or codex, gemini, grok
LEVERAGE_REAL_PROVIDER=gemini scripts/real_rule_check.sh gemini --through-app
```

`scripts/eval_rule.sh` runs the 24 cases of `evals/specific-details/` on
each supported tool's default model, scores them against the bar and
writes the results, `runs.json` and `RESULTS.md` into the suite's folder
([ADR 0013](adr/0013-eval-suites-for-rules-a-model-judges.md)). It spends
up to 30 tool runs per model, keeps the count in `runs.json`, and refuses
(exit 3) a run past three per model, 90 tool runs per model or 270 in all.
`LEVERAGE_EVAL_PROVIDERS` names fewer providers (default `claude codex
gemini`), and `LEVERAGE_EVAL_CODEX_HOME` chooses another folder Codex is
already signed in to. It signs in to nothing. With `LEVERAGE_TOOL_DIR` on
a copy of the stand-in tools in place of `LEVERAGE_EVAL_REAL`, and
`--out <folder>`, anyone may run it; nothing then reaches a provider.

`scripts/real_rule_check.sh` starts the containers under a project of
its own, connects one orchestrator on the named provider (for
`--through-app`, a Gemini login added through Add credential, which the
helper starts), completes two contracts from the suite, one specific and
one vague, and passes when the first is Ready and the second is held for
details within 5 minutes, the log replays and the secret scan finds
nothing: two tool runs. It exits 3 when the tool is not installed.

The approval suite uses 30 main cases and reserves 10 held-out cases for
a wording change under the suite's run rules. The results bind to the
instruction, case set and orchestrator role file. CI checks both suites
offline and compares the registry with the providers that met both bars.
[Approval suite](../evals/approves-actions/README.md)

`scripts/real_mcp_run.sh` checks one Claude Code task to Done over MCP with
a stand-in reviewer. `scripts/real_approval_check.sh` checks an approval
and a stop or owner handoff with a real orchestrator and a stand-in
builder and reviewer. The approved action writes a line to a temporary
test file. Both checks replay the log and scan for secrets. The scripts
accept `LEVERAGE_E2E_SCRATCH` to reuse a Swift build directory.
`LEVERAGE_MCP_CHECK_OUT` selects where the MCP check saves its verified
event list and replay result. `LEVERAGE_APPROVAL_CHECK_OUT` selects where
the approval check saves audited event IDs, task states and replay output.
The outcomes are in [Measurements](IMPLEMENTATION.md#measurements).

## Stopping and rolling back

Quit the app to stop the helper and the agents. To stop the server's
containers and keep the database, for the standard support folder (for
any other, name the installation as under [Restoring](#restoring) and run
`dc stop`):

```bash
docker compose -p leverage-app stop
```

For a server started from the repository, `docker compose down` stops and
removes the containers and keeps the volume. `down --volumes` also deletes
the volume, and with it every row in the database, the log included; it
cannot be undone.

Migrations only go forward, so returning to an earlier version after a
schema change needs a dump made before it ([A dump
now](#backups-and-restore)), restored as under [Restoring](#restoring). The
steps of an upgrade, and of going back, are under
[Upgrading the app](#upgrading-the-app).

## Upgrading the app

An upgrade replaces `Leverage.app` and migrates the owner's database to the
new build's schema. The app has no way back: a new build's migrations stay
applied, and going back is the terminal procedure under
[Rolling back](#rolling-back), which restores a dump and loses the log
written after it. The steps below were read from today's code and from the
tagged betas, and say so where builds differ. None of the terminal steps
has been run on an owner's installation; [Tested, and not](#tested-and-not)
says what has been run, and where.

Every terminal step uses `dc`, `$support`, `$server` and `$project` as
[Restoring](#restoring) defines them when it names the installation. Run
those lines first in each terminal you open, and check what they print:
with a second installation on this Mac, the wrong project, or the wrong
backup folder, is another workspace.

### Before upgrading

Do this while the earlier build is still the one installed and the new one
has never been opened. What is kept here is all a roll back has to work
with.

1. Name the installation ([Restoring](#restoring)), and make a folder for
   what you keep, of this installation and this upgrade alone, outside the
   support folder and outside Applications:

   ```bash
   keep="$HOME/leverage-before-upgrade/${project:?}-$(date +%Y%m%d-%H%M%S)"
   mkdir -p "$keep" && chmod 700 "$HOME/leverage-before-upgrade" "$keep"
   echo "$support" > "$keep/support-folder"
   echo "keeping in: $keep"
   ```

   The folder's name carries the project and the time, so a second
   installation, or a later upgrade, never writes over what this one kept.

2. Record the earlier build's image by its ID, and give it a tag of this
   installation's own:

   ```bash
   before=$(docker inspect --format '{{.Image}}' "$(dc ps -aq api)")
   tag="before-$(basename "$keep")"
   [ -n "$before" ] && docker image tag "$before" "leverage-api:$tag" && echo "$before" > "$keep/image-id" && echo "$tag" > "$keep/image-tag"
   echo "kept image: $(cat "$keep/image-id") as leverage-api:$(cat "$keep/image-tag")"
   ```

   The ID is the earlier build; a tag may not be. A public build's tag
   (`release-<build>-arm64`) is its own, and so is a source build's
   `source-…` tag with its random part
   ([Building the app](#building-the-app)). A tag can still move when it
   was given with `API_IMAGE_TAG`, when the build came before that rule
   (every such build of one version used `leverage-api:0.1.0`, and a clean
   rebuild of one commit reused `source-<commit>`), or when anyone runs
   `docker image tag` by hand. The `api` container still names,
   by ID, the image it was made from until the new build makes it again,
   which is why the ID is read from the container. The tag keeps Docker
   from pruning the image as unused. A public build carries its image in
   its bundle. A source build does not, so save its image too:

   ```bash
   docker image save "leverage-api:$tag" | gzip > "$keep/leverage-api.tar.gz"
   ```

3. Keep a copy of the installed app, with its own path in place of
   `/Applications/Leverage.app`: Update App installs the new build in its
   place.

   ```bash
   ditto /Applications/Leverage.app "$keep/Leverage.app"
   ```

4. Make a dump while nothing writes. A source build needs it: its upgrade
   makes no dump, so this one is the only way back. For a public build it
   is a second copy, because the upgrade makes its own when the schema
   changes ([When the new build opens](#when-the-new-build-opens)). Quit
   the app, then:

   ```bash
   dc stop api sweep backup
   dc run --rm --no-deps backup bin/backup --once
   ```

   The order matters. A dump made while the API runs holds the database
   as it was when `pg_dump` began, so work a seat submits after that
   moment, and the API acknowledges, is in no dump. With the three
   services stopped, everything the API acknowledged is in it. The
   command prints `Backed up to /backups/leverage-<UTC time>.dump`. Copy
   that file twice:

   ```bash
   cp "$support/backups/leverage-<UTC time>.dump" "$keep/"
   cp "$support/backups/leverage-<UTC time>.dump" "$support/backups/mine-$(basename "$keep").dump"
   ```

   The first copy is safe from anything that happens to the support
   folder. The second is the one a roll back restores: the daily rotation
   deletes the original once 14 newer dumps exist, and every
   `bin/backup --once` counts as one, but it never deletes a file under a
   name it did not write. Its name carries this upgrade's time, so the
   dump of an earlier upgrade is never taken for it. A public build is
   then opened again, for Update App.

### Replacing the app

**A public build, with Update App.** Choose **Update App**
([FR-001](PRD.md#subscription)) and leave the app open until it relaunches.
The build that is running carries out the update, so what it asks depends
on that build:

- `v0.1.0-beta.4` and later ask nothing more: Sparkle's window shows the
  check, the download and the installation, and the app relaunches.
- `v0.1.0-beta.2` and `v0.1.0-beta.3` show two of Sparkle's own questions,
  one when the update is found and one when it is ready to install. Choose
  to install in both. Declining either leaves the earlier build installed
  and nothing changed; choose Update App again when you are ready.

Do not quit while it runs: a quit cancels the download, and a quit before
the installation is confirmed skips it.

**When the browser opens the download instead.** Update App opens the
verified download, `https://ageoflever.com/download/mac`, and installs
nothing, when the running app is a source build, when it is not installed as `Leverage.app` directly in Applications or in the
owner's Applications folder (or is reached there through a symbolic link),
when its signature or updater settings do not pass the app's own check, or
when the offered build does not carry a higher source revision than the
installed one. Then the owner replaces the app: let the download finish,
open the disk image, quit Leverage, drag the new `Leverage.app` over the
old one in the folder it is installed in, and open it. Until that is done
the earlier build is still the one installed. `v0.1.0-beta.1` has no
Update App and is replaced the same way.

**A source build.** After step 4 above the app is quit and the three
services are stopped. Replace `Leverage.app` with the new build
(`dist/Leverage.app`) in Finder and open it.

Update App can also answer with a sentence in the side pane and change
nothing: "This copy of Leverage changed on disk. Quit and reopen Leverage
before updating.", "An update is already open. Finish or cancel it before
trying again.", "This update is no longer available." (the offer changed
or was withdrawn) or "Leverage could not open the update. Try again."

Quitting the app stops the helper and its agents but not the Docker
services: `api`, `sweep` and `backup` keep running until the new build
stops or recreates them, or until `dc stop api sweep backup`.

### When the new build opens

On launch the new public build checks its release status, stops the `api`
and `sweep` of the earlier build, starts `db` and runs
`Leverage::Backup.prepare_public_upgrade!` in the backup service before it
starts the API. That call:

1. refuses a schema it does not recognize (a migration version the build does
   not have, or tables with no migration history) and writes
   `<support folder>/backups/.incompatible-<build>`; the app then shows that
   the workspace needs a compatible newer release, and nothing is migrated;
2. when migrations are pending, dumps the database to a private
   `before-upgrade-<build>-<schema hash>.dump` (mode 0600; a retry makes
   `…-retry.dump` and keeps the first), proves that the dump restores into a
   staging database, is migrated there and passes the replay test, and only
   then migrates the live database.

A public build's API refuses to start on a pending schema that this check
has not upgraded. The sweep has no such check of its own: under
`docker compose up` it starts only once the API is healthy, but a sweep
restarted by itself (by Docker, or by `dc start sweep`) runs its passes on
whatever schema the database has. Keep it stopped while you recover by
hand. The `before-upgrade-*.dump` files are not in `backup_runs`, so the
daily rotation never prunes them: delete them by hand when the upgrade has
proved itself. The packaged check is run by public builds only. A source
build makes no dump of its own: its API migrates the live database when it
starts, so the dump of [Before upgrading](#before-upgrading) is the only
way back.

### Verifying

Open the app, then replay the log:

```bash
dc exec -T api bin/rails leverage:verify_log
```

It prints `replay ok, audit ok` for each workspace and exits non-zero
otherwise. Also check `dc exec -T api curl -fsS localhost:3000/up` and the
roster.

### Rolling back

There is no downgrade, in the app or outside it. `bin/restore` migrates
any dump forward to the schema of the image it runs in, so going back
means restoring a dump made before the upgrade with the earlier build's
image, and then opening the earlier app. It always means a restore: that
both builds have the same migrations does not show that the earlier one
can read what the newer one wrote, since a build can change what it keeps
in a column without a migration. It costs the log written since that
dump, it brings back agents removed since and, in a source build, owner
sessions signed out since, and it can cost credentials their saved
secrets. Follow the steps in order, and stop at the first one that does
not print what it should: nothing is destroyed before step 8.

1. Name the installation ([Restoring](#restoring)). Choose the folder kept
   for this installation and this upgrade, and check that it is this
   installation's:

   ```bash
   ls "$HOME/leverage-before-upgrade"
   keep="$HOME/leverage-before-upgrade/<the folder that starts with this project and carries this upgrade's time>"
   [ "$(cat "$keep/support-folder")" = "$support" ] && echo "kept for this installation"
   ```

2. Check that the earlier image is in Docker under the ID recorded before
   the upgrade, and define the command that uses it:

   ```bash
   before=$(cat "$keep/image-id"); tag=$(cat "$keep/image-tag")
   [ -n "$before" ] && [ -n "$tag" ] && [ "$(docker image inspect --format '{{.Id}}' "leverage-api:$tag")" = "$before" ] && echo "the earlier image is here: leverage-api:$tag"
   dc_as() { "${clean[@]}" "API_IMAGE_TAG=${tag:?}" docker compose --project-directory "$server" -f "$server/compose.yaml" -p "${project:?no Compose project is named}" "$@"; }
   dc_as config --images | sort -u
   ```

   It must print `the earlier image is here`, and the last line must list
   `leverage-api:<that tag>` beside the database's image. `dc_as` is `dc`
   with the earlier image in place of the tag in `.env`, which names the
   new build. When the first line prints nothing, load the image
   (`docker image load --input` with a public build's
   `$keep/Leverage.app/Contents/Resources/leverage-api.tar.gz`, or a
   source build's `$keep/leverage-api.tar.gz`), run
   `docker image tag "$before" "leverage-api:$tag"`, and run the check
   again. Without the earlier image, stop: restoring with the new build's
   image only makes the new schema again.

   With no ID recorded before the upgrade, there is nothing to check an
   image against. Never take `before` from a tag already in Docker: the
   tag may have moved since the earlier build made it, and the check would
   then compare an image with itself, and step 8 restore with it. Take the
   image from one of these, and only then set `tag` and, from it, `before`
   (`docker image inspect --format '{{.Id}}' "leverage-api:$tag"`):

   - **A public build's archive.** Load
     `$keep/Leverage.app/Contents/Resources/leverage-api.tar.gz` with
     `docker image load --input`, after checking the copy's signature
     with `codesign --verify --deep --strict "$keep/Leverage.app"`. The
     load sets the archive's tag to its image; set `tag` to the
     `LeverageAPIImageTag` of that app's `Info.plist`.
   - **A source build's saved archive**, `$keep/leverage-api.tar.gz`,
     loaded the same way; `docker image load` prints the tag it set.
   - **A rebuild of the earlier source.** In a checkout of the commit the
     earlier app was built from, run `scripts/build_app.sh`, which tags a
     new image of its own; set `tag` to the `LeverageAPIImageTag` of the
     app it builds, and copy that app to `$keep/Leverage.app`, in place of
     the earlier one, as the app to put back. A build from a
     tree with changes cannot be rebuilt this way.

   Without one of the three, stop.

3. For an earlier public build, check that it may still open a workspace,
   before anything is replaced. A withdrawn build, or one below the
   minimum safe sequence, shows Update required and serves no work
   (`ReleaseGate`), and the restored database would be one that only it
   can open:

   ```bash
   /usr/libexec/PlistBuddy -c 'Print :LeverageBuildID' "$keep/Leverage.app/Contents/Info.plist"
   curl -fsS https://ageoflever.com/.well-known/leverage-releases.json
   ```

   In the manifest, the entry of `builds` whose `id` is that build ID must
   have a `status` other than `withdrawn` and a `sequence` of at least
   `minimum_safe_sequence`. If it does not, or there is no such entry,
   stop: do not roll back to this build.

4. Write down what the restore will bring back and take away, and read
   the paragraphs under [Restoring](#restoring) that explain each: the
   agents removed since the dump you will restore, with their IDs (they
   come back, and the ones the app runs are started again), the agents
   connected since (gone), the owner sessions signed out since (a source
   build's come back), the credentials added or removed since, and the
   removals still pending in `$support/pending-removals` (their secrets on
   this Mac).

5. Quit the app, stop everything that writes, and check that only `db` is
   still running:

   ```bash
   dc stop api sweep backup
   dc ps
   ```

6. Only now make the recovery dump, and copy the file it names into
   `$keep`:

   ```bash
   dc run --rm --no-deps backup bin/backup --once
   ```

   Made after the stop, it holds every piece of work the new build
   acknowledged. Made before it, a submission could arrive after the dump
   and be lost with the database. It is at the new schema: only the new
   build, or a later one, can restore it. If the command fails, stop.

7. Choose the dump to restore, and check that it is of this workspace.
   Your own is `mine-<the kept folder's name>.dump`. A public build's own
   is the newest, by its time, of the
   `before-upgrade-<the new build's ID>-<schema hash>` files: the one
   without `-retry` when this was the first upgrade to that build from
   that schema, the `-retry` one when it was not, because a first file
   that exists is kept and a later upgrade writes the `-retry` file.

   ```bash
   ls -lT "$support/backups"
   file=<the dump's name>
   dc exec -T db sh -c 'psql -U "$POSTGRES_USER" -d leverage_production -AtX -c "SELECT id FROM workspaces"'
   dc_as run --rm --no-deps --entrypoint "" backup pg_restore --data-only --table=workspaces -f - "/backups/$file" | grep -E -o '^[0-9a-f]{8}-[0-9a-f-]{27}'
   ```

   The file's time must be that of this upgrade, and the last two
   commands must print the same workspace ID. A dump of another upgrade
   lacks the work done between the two; a dump of another workspace would
   replace this one with it.

8. Restore it with the earlier image:

   ```bash
   dc_as run --rm --no-deps backup bin/restore "/backups/$file" --replace
   ```

   This is the command that destroys: when the restored copy has passed
   the replay test, the live database is dropped and the copy takes its
   name. A failure before that leaves the database as it was; a dump the
   earlier image refuses as made by a later version was made after a
   migration had begun, and is not the one to restore. Run with the new
   build's image instead, the restore would migrate the dump forward
   again, and the earlier build could not open the result.

9. Check that the database now records exactly the migrations the earlier
   image has. This must print `same schema`:

   ```bash
   in_db=$(dc exec -T db sh -c 'psql -U "$POSTGRES_USER" -d leverage_production -AtX -c "SELECT version FROM schema_migrations ORDER BY version"') &&
     in_image=$(docker run --rm --entrypoint "" "leverage-api:$tag" sh -c 'ls db/migrate | sed "s/_.*//" | sort') &&
     [ -n "$in_db" ] && [ -n "$in_image" ] && [ "$in_db" = "$in_image" ] && echo "same schema"
   ```

   If it prints nothing, the wrong image did the restore, or one of the
   two lists could not be read: do not open any app, and go back to step
   2. The dumps are still in place.

10. With only `db` running, and before any app is opened, close what the
    restore reopened, as far as the product allows
    ([Restoring](#restoring)). For a source build: remove again each
    agent of step 4, and end the owner sessions without an expiry, with
    the two console commands given there, run with `dc_as` in place of
    `dc`. An ID the restored database does not hold is of an agent
    connected after the dump, and needs nothing. For a public build there
    is no such command: the gap is open until step 12.

11. Make sure the earlier app will start the earlier image. Its tag is
    the `LeverageAPIImageTag` of its `Info.plist`:

    ```bash
    earlier=$(/usr/libexec/PlistBuddy -c 'Print :LeverageAPIImageTag' "$keep/Leverage.app/Contents/Info.plist")
    [ -n "$earlier" ] && [ "$(docker image inspect --format '{{.Id}}' "leverage-api:$earlier")" = "$before" ] && echo "the earlier app will start the earlier image"
    ```

    A public build prints the line: its tag is its own, and so does a
    source build whose `source-…` tag has its random part. A source build
    tagged `leverage-api:<version>` does not, because the version's tag now names
    the new image, which the earlier app would start, and which would
    migrate the database forward again. Before moving that tag, see which installations use
    it:

    ```bash
    docker ps -a --format '{{.Label "com.docker.compose.project"}} {{.Image}}' | grep " leverage-api:$earlier$" | sort -u
    ```

    When only this project is listed, move the tag and run the check
    again: `docker image tag "$before" "leverage-api:$earlier"`. When
    another project is listed, do not move it: that installation would
    start the earlier image on its own, newer database. Rebuild the earlier
    source, as in the last way of step 2, and use the app it builds.

12. Put the earlier app back where the new one is installed
    (`ditto "$keep/Leverage.app" /Applications/Leverage.app`, after moving
    the new one away) and open it. It writes its own tag into `.env` and
    starts its services. For a public build, remove at once the agents of
    step 4 in the roster, with every agent's own client still stopped.
    Then run Verify all in Credentials, sign in again or add again what
    needs it, and connect again the agents that are gone.

An earlier public build that finds a newer schema refuses to start rather
than open it. An earlier source build has no such check: its API starts on
the newer schema. Do not open an earlier source build before step 9 has
printed `same schema`.

### Tested, and not

`api/test/integration/backup_restore_test.rb` runs
`prepare_public_upgrade!` against a populated database whose schema is
taken back by more than twenty migrations: the dump is made and proved,
the live database migrates, the log replays, and a newer schema is
refused. `scripts/restore_drill.sh` fills a database at the schema before
the newest migration, migrates it forward in place, and restores a dump
made there over the live database, which it proves was replaced. The app's
in-place update has development checks only
(`mac/Tests/LeverageAppTests/AppUpdateInstallerTests.swift`).

**Never run on an installation:** the steps of
[Before upgrading](#before-upgrading) and of
[Rolling back](#rolling-back), on a public build or a source build; the
restore with an earlier build's image; the two console commands; a full
upgrade between two Developer ID builds on a separate Mac, that is the
real Update App, relaunch and migration of a real workspace together
([Release status and rollback](#release-status-and-rollback)); and
Sparkle's two questions in `v0.1.0-beta.2` and `v0.1.0-beta.3`, which were
read from those tags' code, not seen.

**Known gaps, not built.** The app offers no roll back and no restore. A
restore with an image built before `bin/restore` ended every token in the
dump brings back agents removed after the dump, with their tokens and
their starts, and a source build's signed-out owner sessions; nothing in
the product closes either before the API serves, and for a public build
nothing outside it does. A source build checks no schema before it
migrates or starts, and source builds made before their tags were their
own, or given one `API_IMAGE_TAG`, share an image tag.
Nothing tells whether an earlier build can read what a newer one wrote
when their migrations are the same.

## Operations

The server's logs are `docker compose -p leverage-app logs api sweep
backup`: one `leverage.command` line per command with its timings, the
sweep's passes and each dump. A request's logged parameters keep only
ids, numbers and true or false; every other text, task text among it, is
`[FILTERED]`. Docker keeps at most three files of 10 MB of each
container's output (`logging` in `compose.yaml`), so older lines are
dropped. An existing installation takes that limit when an app built
with it next starts the containers, which makes them again. The Mac
side's logs are under
`<support folder>/logs/`: `app.log` for the app, which says why the server
did not start, `helper.log` and one log per run. The app also writes its
lines to standard error, which a terminal shows when the app is opened
from one. The daily backup is under
[Backups and restore](#backups-and-restore). For the app on the Mac,
routine maintenance is the daily backup and updating with **Update
App**; problems show in these logs and in the health line.

Every image the build pulls is named with a digest: the Ruby base image in
`api/Dockerfile`, which names no separate build frontend, and the
PostgreSQL image in `compose.yaml`
([ADR 0002](adr/0002-pinned-versions-test-tools-and-code-units.md) records
both). `.github/dependabot.yml` asks Dependabot for a weekly, grouped pull
request per ecosystem: the two image digests, the gems of `api/`,
`accounts/` and `hosting/`, the base images of `accounts/` and `hosting/`,
and the Swift packages of `mac/`. Dependabot changes neither the digest
recorded in ADR 0002 nor `api/.ruby-version`; whoever takes such a pull
request changes them in it. An update pull request is reviewed like any
other: the required checks pass, a person reads the diff, and the pull
request answers AR-004 (name, license, pinned version, why). No such pull
request has been opened yet for the image, accounts, hosting or Swift
entries, so that Dependabot can read these files is unverified.

### Updating the model list

The model catalog is `api/contract/models.json`. The server refuses a model
or an effort it does not list, and the Mac reads the same list from the
generated `mac/Sources/LeverageKit/Generated/ModelCatalog.swift`. No
automated job reaches a provider, so the list changes only by a pull
request ([UX-4 and UX-5](../api/contract/decisions.md#app-round-2-ux)):

1. Edit `models.json`. Give each new or changed fact its `evidence` (one of
   the catalog's `evidence_levels`), its `source` and the date it was
   checked (`checked_on`, YYYY-MM-DD). A `documented` fact cites the
   vendor's page by its `https://` address. A `help` or `probe` fact cites a
   file in the repository that names the model or default it evidences.
   Per-model `efforts` are always `documented`.
2. Run `python3 scripts/generate_swift_contract.py` and commit the
   regenerated `ModelCatalog.swift`.
3. Run `python3 -I scripts/check_model_catalog.py`,
   `python3 -I scripts/test_check_model_catalog.py` and
   `python3 -I scripts/generate_swift_contract.py --check`.
