# Leverage first public Mac release

Product requirements · November 29, 2026 · Implementation in progress

The [beta setup requirements](beta-setup/PRD.md) revise the first-launch
and signup journeys below for the next onboarding release.

## Verify frozen review references before the next beta

Before tagging a beta containing the frozen review reference change, run
one static-site review and one web-app review through the shipped runner
with a real provider. Use a read-only snapshot the helper took of each
task. Check that the reviewer can read the submitted files, that claim
and briefing refresh both name that snapshot, and that the workspace
records the verdict. Record runner and provider versions. If the provider
needs to write, resolve its scratch-directory behavior before release.

## Beta download and public signup

The website offers the Mac installer when an individually tagged beta has been
notarized, tested on a separate Apple Silicon Mac, published as a GitHub prerelease and verified by
an anonymous download. Its installation rehearsal ends at the hosted
sign-in screen on CAIO. The marketing homepage offers **Sign up** at both
`ageoflever.com` and `www.ageoflever.com`, independently of the release-gated
Mac download. Signup opens
`https://accounts.ageoflever.com/signup`. The first-user invitation still has
its own release gate.

### TODO before opening public signup

On 2026-12-04 (UTC), the release owner decided, “Publish the buttons after
review and CI; require monitoring before invitations.” The checked main
deployment publishes the homepage signup links after review and CI pass.

- [x] The hosted HTTPS signup form collects email and password at the
  registration route. The account-service suite exercises its throttle.
- [x] A real verification message reached an external inbox and the
  recipient verified the test account on CAIO.
- [x] The owner approved the [Privacy](../marketing-page/privacy.html) and
  [Terms](../marketing-page/terms.html) text on 2026-12-03 (UTC),
  effective 2 December 2026. Both links are on the production signup form.
- [x] On 2026-12-03 (UTC), both website hostnames served the approved
  Privacy and Terms pages with the operator and published contact.
- [x] The release owner confirmed on 2026-12-03 that the private support
  and privacy mailbox passed its receipt-and-reply test.

### TODO before inviting a first public user

Complete the public signup checks above, the [public-site acceptance checks](#acceptance-on-the-public-site)
and the [additional release gates](#additional-release-gates) before the first invitation.

- [x] Confirm the operator receives alerts for signup throttles, delivery
  failures, bounces and complaints. On 2026-12-07 the account service's
  11 alarms read OK and its alert email subscription was confirmed
  ([Alarms](../infra/accounts/README.md#alarms)). No test alert was
  sent. Ticked by an overnight
  ruling under the owner's delegation, which the owner confirms.
- [x] Confirm the Hosted apps email subscriptions. On 2026-12-12, SNS
  reported one confirmed email subscription for each of the alarm and
  spend alert topics. Both matched the addresses configured in the alarms
  stack. This read-only check did not test delivery or the
  [SMS forwarder](../infra/hosted-apps/README.md#the-alerts).
- [x] On 2026-12-04 the release owner accepted the independent-mailbox
  five-minute missing-verification alert without a live test.
- [x] Complete the same-account website and Mac journeys before inviting a
  user to open a board. The release owner chose the existing test account
  and asked to record which steps were tested separately. Accepted by the
  release owner on 2026-12-07 as tested. No separate manual receipt of the
  full journeys is recorded. Automated evidence covers parts only:
  `FirstReleaseGatesTest` in `api/test/integration/first_release_gates_test.rb`
  (the first useful action once after retry, relaunch, sign-out and
  sign-in, and a same-email account with a new UUID refused). The CAIO
  stage receipt is a manual receipt, not automated evidence: it reaches the
  hosted sign-in screen only ([rehearsal](mac-release-rehearsal.md)). The
  signup-to-board steps on a clean Mac have no automated test.

## Outcome

A first-time visitor goes to ageoflever.com, downloads Leverage in one click, creates one Leverage account, and opens their board on a supported Mac. They can start with signup or download. The first invitation contains the public website URL. Everything else the user needs must be reachable from there.

**Launch decision.** The release owner sends that invitation only after a tester completes the live journey below and the owner records the result. A local build, a successful deployment, and an email sent by the identity service each prove only one part of that journey.

## What the visitor sees

| Entry point | Required behavior |
| --- | --- |
| Sticky header | Show **Download for Mac (Apple Silicon)** when a release is approved and **Sign up** together. Keep both actions, when shown, reachable while scrolling, on a narrow screen, with keyboard navigation and at increased text size. Preserve access to the existing navigation and visible keyboard focus. |
| Below the Leverage screenshot | Repeat **Download for Mac (Apple Silicon)** immediately below the preview. Both Download buttons fetch the same file directly, including for signed-out visitors. |
| Before download | Show Apple Silicon, the exact macOS and Docker Desktop versions tested for this release, and internet access for setup. Link to short install instructions. Before the rehearsal, confirm the intended first user’s Mac matches the test configuration. Expand the compatibility claim only as additional combinations pass. On Intel, Windows or mobile, keep requirements and signup readable. |
| Website signup | **Sign up** in the header and main content on either marketing hostname opens the registration form at `https://accounts.ageoflever.com/signup`, whether or not a Mac download is available. After verification, sign in to the hosted account page, which confirms the signed-in address and offers the download once released, or a link back to Age of Lever while unavailable. Refreshing it preserves a valid browser session. |
| Mac first launch | Sign in with the same verified email and password inside Leverage. **Create an account** registers with the hosted service inside the Mac app. Confirm the verification email in a browser, then return to the app to sign in. Resend is available in the app. **Forgot password** opens hosted recovery in the browser. A canceled attempt can be retried. |
| Help | From install instructions and first-run errors, offer setup help and a working support route. Use the repository’s issue tracker for ordinary problems and private reporting for security issues. Tell users which app/macOS/Docker versions to include and to omit credentials, codes and personal workspace content. |

Keep the existing blue-and-gold page, board preview, Handoff section above Imaginarium, and interactive marketing demo. Its simulated workflow stays labeled as a preview.

## One Leverage account

- Follow the Campus account pattern. A dedicated Leverage Rails service at `accounts.ageoflever.com` owns one durable PostgreSQL account record per person, a normalized and unique email address, a password hash and an immutable UUID. Website signup and Mac signup both reach this service. Campus and Leverage have independent user databases. Leverage stores its account UUID as the local workspace owner. The first public signup receives ordinary user privileges.
- Website and app both support signup, sign-in, verification resend, password recovery and sign-out. A repeat signup points the person toward sign-in or recovery. Expired codes, cancellations, missing mail and temporary service outages have a retry path. Verify delivery to an ordinary external address eligible for public signup.
- On the public Mac welcome screen, **Create an account** uses the same
  fields as **Sign in**. Registration and resend use the hosted account
  service. The verification link opens in the browser and asks for the
  registration password. Return to the Mac to sign in with the verified
  account. The registration screen links to Privacy and Terms and says
  where to delete the account.
- Browser sessions use an opaque, revocable, host-only Secure, HttpOnly,
  SameSite cookie. Protect every state-changing browser request against CSRF.
  The native client posts credentials over TLS to the fixed account host,
  keeps its own opaque bearer token in macOS Keychain and does not handle
  browser cookies. Each transport accepts only its own session type.
  Successful native session validation extends its idle deadline to 30 days
  within its maximum age of 90 days. Browser sessions retain their fixed
  expiry. Keep tokens and passwords out of URLs, logs, analytics, the
  marketing site and the local database. Store session-token digests
  server-side and enforce expiry, revocation, verification and
  disabled-account checks on every authenticated request. Use purpose-bound,
  expiring, single-use email verification and password-reset flows. Reset
  invalidates prior sessions. Both marketing hostnames enter at the same
  hosted origin.
- The app requests a one-minute, single-use workspace grant using its native
  bearer. The local API redeems that grant at the fixed hosted origin and
  checks the current verified account UUID. The hosted bearer stays with the
  account service. Expired, reused or revoked grants cannot authorize workspace
  access. Bind first ownership atomically and preserve it across retries,
  relaunch, reinstall over the same data, password reset and verified email
  changes. Production builds replace the development password setup. An empty
  installation creates one workspace on first sign-in. On a Mac with one
  existing local owner, ask for the earlier local password. Send that
  password only to the local API with a fresh grant. After verifying the
  password, link the workspace once and record only the two identifiers in
  the log. Rate-limit attempts to prove local ownership. A different account
  UUID sees a prompt to sign in as its owner and cannot read or overwrite
  its data.
- A signed-in owner can reopen local work for up to seven days after the last
  successful online owner validation. Show when the internet is required
  again. Keep a device-local session record with the stable owner ID and
  last successful validation, independently of the hosted token. Validate by
  a fresh authenticated round trip at launch, on reconnection and during
  active use at least every 15 minutes when online. Accept only a response
  for the same current, enabled account UUID. Reading a cached token never
  extends the window. A network fault, redirect, malformed rejection, rate
  limit or service error preserves the original deadline. An explicit
  rejection of an expired, revoked, disabled or deleted native session locks
  the workspace on the next online check. An offline Mac cannot observe
  remote revocation until it reconnects and locks by the seven-day deadline.
  The release-status cache is subject to the same deadline.
- Follow [FR-053](PRD.md#hosted-workspace-access) for offline lease
  accounting and recovery after expiry. After expiry, fresh online proof
  can reopen the workspace using an active native session without another
  password. Clients can retry refused commands within the same work lease
  once the workspace reopens.
- Sign-out and loss of valid access close the board and prevent new work.
  Sign-out ends the named device session regardless of clock state. Finish
  local cleanup after the API confirms the device session was deleted or
  was already absent. Backup and maintenance may continue. The workspace
  stays on disk. Registering again with an earlier email does not grant
  access to that workspace. Explain this consequence before deletion. Web
  and app use the same credentials and manage their sessions separately.
- Keep boards, files and AI-provider credentials on the Mac. Keep every Leverage-managed AI-provider secret in macOS Keychain. For provider CLI sign-ins, leave credentials in the provider’s own protected storage. Never copy secrets into PostgreSQL, exports, backups or logs. The database may store nonsecret references and display metadata. Explain what is sent to the identity service during signup and to the selected AI provider when a user runs a task. The user can sign up, install and open their board without billing or AI-provider setup.

### Privacy, support and recovery

- At signup, publish Privacy and Terms links and a monitored private contact that a user can reach without a GitHub account. Explain identity and email processing, local storage, AI-provider data transfers and how to request export or deletion. Prove the private contact by receiving and responding to a test message before the invitation.
- Provide **Export workspace** while the owner has a valid session. Let the owner save readable projects, task descriptions and results locally. Exclude Keychain items, sessions, server credentials and authentication tokens. Treat exported work as private and explain safe storage. Provide the existing backup/restore procedure for same-owner recovery. Test both export readability and a restore that retains the original ownership check. A portable export remains readable if the hosted database is lost. Support may help the owner recover their exported work without granting access to a locked workspace.
- Accept deletion through the private contact or account screen. Verify a fresh sign-in as the owner, explain local retention and when offline access ends, offer export first, and require explicit confirmation before deleting. Test with a disposable identity. A deletion request from an unverified email alone cannot authorize it.
- Tell users that the Leverage lock controls ordinary app and API access. The macOS login, disk protection and filesystem permissions protect local files from other people on that Mac. Restrict the local API to loopback, keep PostgreSQL internal to Compose, generate per-installation secrets, and authenticate all routes that expose user data or change workspace state. Health checks disclose no workspace data. Inspect the packaged production bundle and local service configuration to confirm the development owner-login and setup endpoints cannot grant access.

## Installer and first use

1. Build the Apple Silicon disk image from a tagged commit on checked, merged `main`. Integrate the local packaging work with the current app and production sign-in. Include the runnable app, required helpers and matching local API image. Pin dependencies fetched on first launch, including PostgreSQL. A new user can install without a GitHub login, source checkout, Xcode, Homebrew, terminal commands or a developer’s configuration.
2. Developer ID sign the app and its nested executables with hardened runtime and timestamp. Sign the DMG, obtain Apple notarization and staple as appropriate. Verify signatures, the stapled ticket and Gatekeeper against the exact artifact to be distributed. Record the SHA-256 after final packaging.
3. Show Finder instructions to open the DMG, drag Leverage into Applications and launch it. Before starting the workspace, check host architecture, macOS and Docker compatibility. For Apple Silicon, publish the minimum combination actually tested, list the exact tested versions, and retest on a Docker or macOS major update before widening support. Present a clear requirement and recovery action for an unsupported configuration. Detect missing or stopped Docker Desktop. Offer its official installer or an action to start Docker, then **Retry** in place. Show progress for first-run downloads and server startup. A missing network, interrupted download or restart can be retried without resetting the workspace or duplicating setup.
4. On the board, the user can pick an Imaginarium item and send it to their board, or add a task. Verify a named example survives quitting and reopening the app. If running it needs AI-provider access, explain what to configure and show the task’s actual state. Verify any claim of a delivered result with a real supported provider configuration, including the builder, reviewer and orchestrator required by the shipped rules. Keep simulated handoffs visibly identified. The signup and install acceptance test ends with a usable, persistent board.

### Updating a Mac that already has Leverage

On online launch, read a first-party HTTPS release manifest with the latest approved version, minimum safe build and release status. Package a unique build identifier in the app. If its installed build has been withdrawn, show **Update required**, provide the verified stable download when available, and offer help and a
chooser that shows a previously saved workspace export in Finder. A blocked build opens no workspace, so it cannot make a new export. Pause task execution and writes before opening an incompatible workspace. Record the last valid manifest locally. A first install must obtain a valid status for its exact build identifier before opening a workspace. An unknown build, missing manifest or malformed status gives a retry/help screen. An explicitly listed draft candidate may run during rehearsal while its GitHub asset stays private. A previously validated installation can continue through temporary network failures within its offline allowance, subject to any already known withdrawal. The user applies a required replacement from Finder. For an optional update, the signed-in side pane offers **Update App** under [FR-001](PRD.md#the-account-menu-functional-requirements). Eligible signed installations confirm the update and relaunch in place. Source builds open the verified download. The fresh-install rehearsal and the two-build in-place upgrade rehearsal are separate checks. The in-place rehearsal is tracked in [Implementation](IMPLEMENTATION.md#waiting-for-the-owner).

Check the database schema before startup or migration. Refuse an incompatible newer schema, make and verify a restorable backup before changing existing data, and recover without overwriting the only copy. Exercise an upgrade and a refused downgrade on disposable work. On a first-release withdrawal with no safe replacement, both the manifest and the website show the pause and private support route.

## Publish and maintain “latest”

The permanent customer download is <https://ageoflever.com/download/mac>.
The repository README, sticky header, button below the preview, enabled
hosted-account Download, and Mac replacement button use that path. A click
from a tab opened before a promotion or rollback retrieves the build
approved at click time. The response is a DMG attachment. When the channel
has no approved build, the URL gives a readable availability page.

A single release command on the trusted build Mac must:

1. Select a first-parent commit on `main` without waiting for CI, assign its
   beta tag, and resume an interrupted release using the same artifact
   identity. See [Selecting a release commit](DEPLOY.md#selecting-a-release-commit).
2. Sign with the Mac's authorized Developer ID identity and notarize in
   the protected GitHub release environment with its stored Apple credentials.
   Staple the ticket and record the source, build UUID and final SHA-256.
3. Register the draft as a candidate while the previous approved build
   remains downloadable. Verify the exact DMG on CAIO with normal
   Gatekeeper, install it, and observe the installed app's sign-in screen.
4. Publish the rehearsed GitHub prerelease. Verify its anonymous download,
   then promote the same bytes at the permanent URL. Promotions and
   withdrawals update live release state, independently of site or README
   commits. An ordinary website deployment preserves that state.
5. Download anonymously from GitHub and both website hostnames on CAIO.
   Report production success only when all three hashes match the rehearsed
   DMG. Record the tested Mac and Docker versions. Preserve the evidence
   from a failed stage so the operator can retry.

The full account launch has these additional requirements.

| Order | Owner and evidence |
| --- | --- |
| 1. Establish prerequisites | Provision the Leverage account host with TLS, a durable PostgreSQL database with deletion protection and tested encrypted backups, stable signing secrets, and a transactional sender. Verify the sending domain and sender authentication, external delivery, available quota and headroom for signup, resend and reset. Limit requests by address and client. Before the first invitation, confirm operator alerts for throttles, delivery failures, bounces and complaints, and record the owner’s decision on the five-minute independent-mailbox probe (accepted without a live test on 2026-12-04). Use the trusted Apple Silicon signing Mac and the protected GitHub notarization environment. Identify a clean test Mac and a support owner. |
| 2. Prepare production identity | Deploy the Rails account service, database schema, signup, verification, sign-in and recovery pages. Test real external mail, session revocation and restore of the same account UUID from backup. Keep public marketing actions hidden during draft testing. Both website hostnames use the canonical account host. Confirm no board, task or AI-provider credential reaches it. |
| 3. Stage the exact artifact | After required checks pass on the release commit, upload the final DMG and checksum to a draft GitHub release. Before the rehearsal, publish the first-party status manifest with the exact staged build identifier explicitly marked as a candidate, preserving the status of all existing builds. Verify the candidate can read its own status from the production URL. The tester browser-downloads that draft using maintainer-authorized access and rehearses Finder installation with Gatekeeper enabled. Start with no Leverage data, developer tools, preloaded container images or existing provider sessions. Exercise both signup orders against the production identity service with this exact draft DMG, using the test entry point for website signup and the draft asset for installation. Record the exact passing Mac and Docker versions for publication. |
| 4. Promote | Keep every installer in draft until its production account and installation tests pass. Keep the GitHub release tag immutable. Use the release channel to select the current build. From a logged-out browser, follow the permanent URL, download the entire file, compare its SHA-256 and confirm the expected version. Limit publish rights to designated release operators, serialize promotions and confirm the permanent download serves the tested bytes. Promote that existing candidate entry to approved using the same rehearsed identifier. Check the public checksum after each promotion and rollback and periodically while the download is offered. Alert the release owner on mismatch, withdrawal or HTTP failure. |
| 5. Publish the website | The marketing Download buttons follow channel availability. Once production identity passes its tests, enable Sign up through the checked website deployment. The account-service operator enables the signed-in page’s Download with `LEVERAGE_PUBLIC_DOWNLOAD_ENABLED=true` at the same time as catalog approval. Test all three Download placements and the unavailable-download state. When withdrawing without a replacement, unset the account Download flag. While the flag update propagates, the release channel serves its availability page with links to Installation help and Age of Lever. If the channel already serves the older availability page, run the release channel’s idempotent init to refresh it. Check the deployed HTML, links to the canonical account host, and all three button placements on HTTPS at both the apex and www. |
| 6. Invite | Complete the live acceptance checks below. Record the tag, commit, artifact digest, notarization result, site deploy run, compatibility, test outcomes and owner in the release record. Give the first user the website URL, the supported Mac requirements and the help route. |

## Acceptance on the public site

| Test | Pass condition |
| --- | --- |
| Download first | In a logged-out browser on a clean supported Mac, click Download on the live site, install via Finder, and open Leverage with normal Gatekeeper settings. Follow the app signup path using an external inbox, verify the email, return to the app, and open the board. Confirm that this same account can sign in on the website. |
| Sign up first | In another clean session, start from the other public hostname with a fresh test identity. Verify email, land on the confirmation page, download there, install and sign in on the Mac without registering again. Confirm the same account UUID on both surfaces using redacted test evidence. |
| First useful action | In the shipped Imaginarium, open **Pocket to-do**, choose **Try it** and **Send to Ready**, then find the new card on the board. Quit and reopen, then sign out and sign in. The owner sees the same task exactly once. A setup dependency or missing provider gives an actionable message and preserves the task. |
| Recovery and isolation | Exercise missing/stopped Docker, interrupted first-run download, canceled native sign-in, verification resend and password reset. Recovery resumes the same installation. The account still owns its task after recovery. Expired verification and reset links, reused single-use links, and revoked sessions and a different person’s sign-in leave the workspace locked to its owner. |
| Public presentation | Both marketing Download placements on both domains, and the Download on the hosted signed-in page, yield identical verified bytes. Sign up, help and the post-verification return work with a keyboard. Check a narrow viewport and unsupported device. Neither a prerequisite nor an error leaves the user guessing what to do next. |

The tester records the last completed step and observed error for any failure. Never put email addresses, tokens, passwords, verification codes or workspace data in a public release record. The maintainer checks in with the first user through the agreed support channel and records whether they reached their board, with their permission.

### Additional release gates

Swift tests in macOS CI use injected clocks to cover the seven-day boundary,
rollback, forward jumps, hosted revocation on the next online check, and a
simulated boot change.

| Gate | Evidence required before the invitation |
| --- | --- |
| Offline ownership | Reopen offline just before and exactly at seven days using a controlled clock. Confirm an outage preserves the original deadline and a cached token cannot advance it. Check sign-out, online and offline password reset, revoked and expired native sessions, disable/delete, and offline expiry across restart. Confirm sign-out and revocation stop managed runs. Confirm rollback preserves a valid lease, a forward step can expire it, and correcting the clock leaves expiry in place. After online recovery, confirm agents can retry their original commands within the work lease. Reconnect a disabled user with an active session and confirm access locks. |
| On-device recovery | Reinstall over an existing task and retain its owner. Restore a backup from before hosted accounts and link it with the earlier local password. Confirm wrong or absent proof and a different account UUID cannot claim it. Export readable content. Confirm a same-email registration after deletion cannot open it. |
| Withdrawal rehearsal | With a controlled manifest and disposable workspace, withdraw an installed build, show the user how to get the replacement, refuse a newer schema and restore a pre-migration backup. Independently trigger a checksum mismatch alert and a missed verification-mail alert. Record evidence that the operator received both. |
| Private user help | Open the privacy and terms pages from the real signup entry, request help without GitHub, and complete verified deletion of a disposable identity end to end. Inspect the local listener addresses and confirm production authentication protects workspace routes. Inspect the shipped app and its bundled API to establish that development login and setup cannot grant access. Verify with disposable credentials that database dumps, exports and logs contain no provider secrets. |

The release owner accepted these four gates on 2026-12-07 as tested. No
separate manual receipt is recorded for any of them. The checks below are
the automated evidence that exists, and the manual parts the table names
are not covered by it. This ruling does not cover the
[acceptance on the public site](#acceptance-on-the-public-site) or the live
journey of the Launch decision, so those still hold the first invitation.

- [x] Offline ownership. Accepted by the release owner on 2026-12-07 as
  tested. CI evidence: `HostedOfflineTests` in
  `mac/Tests/LeverageKitTests/HostedOfflineTests.swift` (the seven-day
  boundary, rollback and correction, boot changes, restart, a hosted
  rejection on the next online check, and inconclusive responses that keep
  the deadline), `HostedSessionInvariantsTests` in
  `mac/Tests/LeverageKitTests/HostedSessionInvariantsTests.swift` (sign-out,
  revocation and account deletion across restart) and
  `HostedSessionGateAppTests` in
  `mac/Tests/LeverageAppTests/HostedSessionGateAppTests.swift` (the app
  stops sending requests of a signed-out or revoked hosted session and
  reports sign-out the Keychain or device API did not confirm). Sign-out
  stopping the helper is covered by `AppModelTests.swift` ("Sign out ends
  the session on the server, forgets it here, stops the helper and shows
  Sign in"), and a disabled owner failing to authenticate on the account
  service by `accounts/test/integration/accounts_test.rb`. No cited
  automated evidence covers online or offline password reset on the Mac,
  reconnecting a disabled user with an active session, revocation stopping
  managed runs, or agents retrying commands after recovery. No manual
  receipt is recorded.
- [x] On-device recovery. Accepted by the release owner on 2026-12-07 as
  tested. CI evidence: `FirstReleaseGatesTest` in
  `api/test/integration/first_release_gates_test.rb` (the earlier local
  password cannot move a bound workspace to a same-email account with a
  new UUID), `api/test/interfaces/hosted_owner_session_test.rb` (adoption
  checks the earlier password and records only the two ids),
  `api/test/integration/backup_restore_test.rb` (a backup from before
  hosted accounts restores, migrates and links with the earlier local
  password; a restore keeps a hosted owner's binding and drops its
  sessions) and `scripts/restore_drill.sh`. Reinstalling over a task and exporting
  readable content have no automated evidence here, and no manual receipt
  is recorded.
- [x] Withdrawal rehearsal. Accepted by the release owner on 2026-12-07 as
  tested. CI evidence: `scripts/test_mac_release_channel.py`,
  `scripts/test_beta_download.mjs`, `ReleaseWithdrawalDrillTests` in
  `mac/Tests/LeverageKitTests/ReleaseGateTests.swift` and
  `ReleaseStartupTests` in `mac/Tests/LeverageAppTests/AppModelTests.swift`,
  as described below, `api/test/integration/backup_restore_test.rb` (a
  packaged upgrade restores its private backup before migration and
  refuses a newer workspace, at API level) and
  `mac/Tests/LeverageAppTests/FirstReleaseRecoveryTests.swift` ("a newer
  workspace schema stops before sign-in and the helper"). The CAIO receipts
  that the release process records are manual and cover installation to the
  hosted sign-in screen, not withdrawal. The installed app's Update
  required screen, the installed-app rehearsal of the newer-schema refusal
  and pre-migration restore, and both operator alerts have no automated
  evidence, and no manual receipt is recorded.
- [x] Private user help. Accepted by the release owner on 2026-12-07 as
  tested. CI evidence: `scripts/check_release_bundle_access.sh` with
  `scripts/test_check_release_bundle_access.sh` (the bundle carries the
  hosted sign-in markers, no `compose.yaml` or API image, no
  `LSEnvironment`, and matching build IDs),
  `scripts/runtime-prototype/native/test_serve.rb` (CI runs it; the API
  adopts the loopback listener that `runtime.rb` reserves),
  `accounts/test/integration/account_deletion_test.rb` (account deletion)
  and `scripts/e2e_credentials.sh` with `scripts/secret_scan.py` (secret
  scans of stand-in runs, with no scan of exports). Opening the pages
  from the real signup entry, help without GitHub and a verified deletion
  of a disposable identity end to end have no automated evidence, and no
  manual receipt is recorded.

The table above says these gates need evidence before the invitation. The
owner's acceptance replaces the manual receipts for these four gates, and
the gaps listed with each gate stay untested.

Mac release packaging runs [the bundle access check](../scripts/check_release_bundle_access.sh)
before creating the disk image. It checks the hosted sign-in markers, that the
bundle has no `compose.yaml` or API image and no `LSEnvironment`, and that the
build IDs match. The loopback-only API binding is enforced by `runtime.rb` and
tested by `scripts/runtime-prototype/native/test_serve.rb`.

The channel and app part of the withdrawal rehearsal runs in CI with stand-ins
and no network. `scripts/test_mac_release_channel.py` drives the release
channel tool through a first release, its withdrawal with no replacement, a
replacement, and a rollback. It publishes the catalogs in
`scripts/fixtures/release-withdrawal/`. The tool must refuse to promote,
register again or select a withdrawn build as a replacement. The permanent
download must serve the approved bytes or the availability page.
`scripts/test_beta_download.mjs` checks that both website Download buttons
follow those catalogs. The `ReleaseWithdrawalDrillTests` in LeverageKit read
the same catalogs as installed and first-install builds. A withdrawn build
must stay withdrawn and offer the replacement once one is approved. The
local permit that the API and sweep read must close. A malformed, stale or
missing catalog must end the cached permit, and an outage may use it only within
both offline allowances. A LeverageApp test withdraws the build of a signed-in
workspace and checks that the board closes, the helper stops and the API
and sweep pause.

The pre-migration backup restore and the refusal of a newer workspace are
tested at API level by `api/test/integration/backup_restore_test.rb`, and the
app's stop on a newer workspace schema by
`mac/Tests/LeverageAppTests/FirstReleaseRecoveryTests.swift`. The rest of the
gate stays manual on a disposable workspace, with no receipt recorded: the
installed app's Update required screen, the installed-app rehearsal of the
newer-schema refusal and the pre-migration restore, and both operator
alerts. A withdrawal cannot be reversed. A
replacement build restores the download and the workspace.

## If launch fails

Pause invitations. If an artifact is defective, roll the channel back to the last verified compatible release, check its anonymous download and checksum again, and withdraw the bad asset under the release owner’s control. On the first release, take the defective download out of service at GitHub as well as on the site. Mark the affected installed build as withdrawn in the release manifest and contact invited users privately using the agreed support channel. For a signup outage, show an availability message at the affected entry points and preserve existing accounts and workspaces. Redeploy the site through its normal workflow, verify both hostnames after cache invalidation, and repeat the failed journey before resuming. Preserve local data on rollback. Never start an older app against an incompatible workspace schema.

## Starting point for implementation

The marketing site is online. The last observed public DMG URL returned HTTP 404. The packaging rehearsal at `c442729` produced a 152 MB locally signed Apple Silicon DMG. Its disk image, app signature, four executable architectures, source stamp and bundled API image tag passed inspection. That build used development sign-in. Before a first invitation, record the exact commit with the hosted-account clients, verify production mail and signup, and notarize and rehearse the replacement DMG on a clean Mac. The production signing job requires Leverage-authorized Apple credentials.

The release owner can begin identity provisioning and notarization setup in parallel. Those external dependencies determine whether tonight’s invitation is feasible. Billing, workspace sync between Macs, moving workspaces between installations, unattended installation of updates and other operating systems are outside this first release.

[Current Leverage implementation](https://github.com/yuric/leverage/blob/e8b269ea85725df87e98f42d6f614b5da659b84e/docs/IMPLEMENTATION.md) · [Apple distribution guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) · [Docker Mac installation](https://docs.docker.com/desktop/setup/install/mac-install/) · [Leverage support](https://github.com/yuric/leverage/issues) · [Private security reports](https://github.com/yuric/leverage/security/advisories/new)
