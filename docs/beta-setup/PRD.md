# Beta setup on Mac

A first-time owner should be able to create a Leverage account, open the
Task board, and connect a provider login without guessing how to recover
from a failed step.

The December 2 beta session exposed seven pieces of work. The email entered
in Credentials names a provider login. The email on the welcome screen
identifies a hosted Leverage account. Each has its own recovery flow. The [Fable review record](review.md)
records the decisions incorporated from the adversarial review.

## 1. Start Leverage without a separate Docker installation

**Problem.** First launch depends on Docker Desktop. The bundle starts
PostgreSQL, the Rails API, the timer sweep and daily backup through Compose.
Deploy a live app also uses Docker to build the image the owner approves.
Removing the startup check alone would leave the Task board without a server.

### Subtasks

1. Evaluate a signed Apple Silicon bundle containing the existing Ruby,
   Rails and PostgreSQL services. Measure installed size, first launch,
   peak memory and idle use against the beta on the same Mac. Use those
   measurements as comparison budgets and record any overrun for the owner. Check native gems, service
   startup and shutdown, loopback access and the restricted database role.
2. Compare an app-managed Linux VM that reuses the release images. Include
   guest updates, disk growth, startup and entitlement costs. Evaluate a
   pinned standalone BuildKit worker
   inside the VM for live-app builds, either alongside the workspace
   services or on demand for a native workspace. Build the existing
   filtered Linux arm64 context, retain the image locally through approval
   as an OCI layout and test a separate digest-preserving push under the
   existing scoped grant. Count the pusher and guest updates. Evaluate
   Apple Containerization against the supported macOS floor. A hosted
   builder would upload the workspace build context and change the local
   build boundary, so it needs a separate owner decision.
   Compare how many runtimes each option requires us to maintain. A guided
   Docker Desktop download is the lowest-change fallback. Bundling Desktop
   requires verified redistribution terms and still entails user acceptance.
3. Rehearse a fresh install, an upgrade of a populated Docker volume and a
   failed migration on disposable data. Use a PostgreSQL dump and restore. If Docker is stopped,
   prompt to start it for export and allow retry. Keep the source volume
   recoverable and exercise rollback before cutover.
   Verify release permits, offline unlock, sweep, backup, restore and replay.
   Record the simplest passing option and its operating costs in an ADR
   before changing the default runtime.

**Evaluation acceptance.** The ADR compares measured costs and records
which options passed both workspace and live-app rehearsals. If none
passes, return the measured trade-offs to the owner. A guided Docker
download is an interim option only.

**Docker-free release acceptance.** On a supported Mac without Docker, open the public build,
sign in, open the board, complete a stand-in task, quit and relaunch with
the task intact. On the same Mac, build a live app with Docker Desktop,
Docker CLI and Docker Engine absent. Verify that pushing before approval is refused, the registry
manifest digest matches the digest the owner approved, and a different
digest is refused on the disposable rehearsal target. Include this result in the runtime decision.

The Mac workspace records the owner's approval. Before approval it issues
no deploy request, and the helper must not request upload access. After
approval the helper requests a scoped grant for the approved digest.
Hosting binds the grant and the deploy to that digest. Verify both the
absence of an early upload request and the final registry digest.

If the Mac loses the approved image, Leverage keeps any live version
serving. The owner can return the same task for rework, including after
deployment has started. The replacement files go through a new snapshot,
review and build. The owner approves the new image digest before the
helper requests a push grant. Earlier approvals cannot authorize it.
Contract edits retain actions that already started or finished. If another
outward action was still underway, the owner decides whether it finished,
can be waived or should be offered again before the builder continues.
If its approval was overturned after it started, its Stopped item must be
settled first. The passing review finishes the task when every other action
is already done and Deploy was waived.

## 2. Create the Leverage account inside the public Mac app

**Problem.** Create an account opens a website. The account service already
accepts native JSON registration, sends verification mail and issues a
native session after verified sign-in.

### Subtasks

1. Put Sign in and Create an account on the first hosted sign-in screen.
   Reuse its email and password fields and the hosted client. Send the
   existing registration request. Offer the web form's Privacy, Terms and
   account deletion information in the Mac form.
2. After an accepted request, show Check your email, Resend and Sign in.
   Keep the existing browser confirmation from the email link, with its password check. Preserve the
   email on return, clear the password and distinguish invalid input,
   rate limiting and service unavailability. Repeat registration keeps the
   service's account-neutral response.
3. Test registration from the app, confirmation from the email, then native
   sign-in and workspace binding. Cover existing verified and unverified
   accounts, resend, offline launch and an existing bound workspace. A JSON
   registration with no cookie returns the same 202 notice for a new or
   existing valid address. Premature sign-in uses the service’s neutral
   email, password and verification guidance.

**Acceptance.** A new owner enters registration details in Leverage and
reaches their board after verifying their email. Registration alone grants
no session. An existing owner can sign in from the same welcome screen.

## 3. Make provider Install work and explain failures

**Problem.** The screenshot shows a failed Codex installation. On December
2, read-only GETs from the development Mac followed the Codex script to
releases.openai.com and Claude's script to downloads.claude.ai. Both
returned installer scripts with status 200. The shipped beta-3 and the
pre-fix catalogs allow only the starting hosts. The helper rejects the final URL
before running either script. This reproduces one cause independently of
the beta user's machine. A read-only macOS URLSession probe also received
scripts at the permitted Antigravity and OpenCode hosts. Tool execution
and sign-in on the beta user's machine remain unverified.

### Subtasks

1. Cover these two legitimate destinations and an unlisted destination in
   the real catalog policy tests, including cross-provider rejection. Correct the harness descriptors and
   regenerate the Swift contract. Keep HTTPS and exact host validation.
2. Trace download, execution, tool discovery and version check separately.
   Report a disallowed final host as rejected and a network or HTTP
   failure as unreachable. Use the existing failure values for a bounded
   message about the failing stage. Show progress after
   Install and a usable next action on timeout or helper loss. Recover an
   outstanding install before starting a duplicate. On follower expiry,
   clear the busy state, retain the request ID and let Retry check its
   status. Cover this with a model test.
3. Immediately after the catalog fix, exercise the two affected installers
   in a clean helper environment. Rehearse every offered installer. Check
   the vendor's expected shell, noninteractive behavior, executable folder
   and version probe. Rehearse the public app on a clean Apple Silicon Mac
   and record each tool/version/outcome. Recheck destinations read-only during
   beta release rehearsal to catch future CDN changes. A provider without a documented
   installer continues to show its existing manual guidance.

**Acceptance.** One click makes progress visible, finds the installed tool
and resumes its sign-in check. A failed attempt explains where it stopped
and leaves retry and the manual source available. A passing stand-in alone
does not establish that a vendor installer works on a clean Mac.

## 4. Retry the same provider login name after an interrupted Add

**Problem.** Add reserves the name before checking the login. Credentials
lists only previously verified rows. A completed failed Add deletes the
provisional row, but cancelling the sheet stops only the client follower.
An outstanding Add can therefore refuse the same name and remain invisible.

### Subtasks

1. Reproduce with a made-up login name by closing Add during the install
   wait, reopening Credentials and entering the same name. Repeat after
   app relaunch, lost response, helper restart and terminal failure.
2. Match an outstanding Add within the owner's workspace, provider and
   kind using the existing name normalization. Follow the same helper
   request by ID on reopen or local follower timeout. Explicit Retry of a
   failed, missing or stalled request supersedes it and queues one fresh
   attempt atomically. An unanswered command reuses its idempotency key.
   Keep verified duplicate names and single-login limits effective. A
   single-login slot with another name points to its unfinished row.
   A login retry cannot adopt an API token check or its secret.
3. Serialize retry with success, cancellation and another open sheet. A
   stale result must never activate or delete a newer attempt. Successful
   recovery emits credential.added once and leaves one usable login.

**Acceptance.** The same name can connect after any interrupted or failed
Add without waiting for a hidden timeout or choosing a different name.

## 5. Edit or remove an unfinished provider login

**Problem.** An owner who mistyped a name or abandons setup cannot reach
the reserved login from the Credentials list.

### Subtasks

1. Show recoverable login attempts in Credentials with their name, provider
   and setup state after relaunch, including rows created by older builds.
   Return them separately from verified credentials. Refresh pending logins
   on open, owner action and helper result, even if the event sequence is
   unchanged. Connect, Handoff, plan counts and work selection use only
   verified credentials.
2. Offer Resume, Edit name and Remove. Edit changes the display name,
   including duplicate checks. Remove releases the reserved name and the
   single-login slot. Reuse existing sheet controls and confirmed cleanup
   where their semantics fit a login that has never been added.
3. Test edit, cancel and remove while the helper is waiting and while its
   answer arrives. Keep confirmed accounts and their provider storage safe.
   Reopening the app must complete an interrupted removal.

### Login attempt lifecycle

| Owner sees | Owner action and server effect |
| --- | --- |
| Checking or waiting | Resume follows the current request. Explicit Retry supersedes it. Closing the sheet leaves it recoverable. |
| Setup failed or interrupted | Keep the unverified login visible. Retry the same name, edit the label or remove it. Previously deleted failures can start a fresh Add. |
| Connected | Only successful checks add the credential and emit its event. A previously verified login uses its existing controls. |
| Removed or superseded | End the old request with the removal marker before cleanup. Ignore late reports. An old helper can clean only its own attempt folder. A Mac-wide sign-in survives. |

**Acceptance.** The owner can see, correct, retry or abandon an unfinished
login from Credentials. Removing it permits Add with the original name.
Pending changes create no credential-added or removed event. Replay and
credential order reflect only verified accounts. Exercise both a
per-account login and a Mac-wide single login.

## 6. Copy the manual installation command

**Problem.** The install sheet shows a URL inside a sentence. It has no
copy action and the URL alone cannot install the tool in Terminal.

### Subtasks

1. Show a selectable command and Copy command beside Install. Derive the
   command from the vendor's documented invocation. Keep a literal catalog
   command where the existing URL and shell cannot express it. Verify the
   clipboard text against each vendor command. For another installer kind, show its verified manual
   instructions and label a copied link as a link.
2. Copy exactly the displayed command, without punctuation from surrounding
   prose, account data or secrets. Give keyboard and VoiceOver users the
   same action and a brief copied confirmation.
3. After a manual install, recheck the executable and continue the current
   Add. Test the pasted string and recovery after the automatic install
   failed. Exercise the reopened-sheet case after login recovery lands.

**Acceptance.** An owner can copy a runnable vendor command before or after
Install fails, paste it into Terminal, then finish connecting in Leverage.

## 7. Sign up from the marketing homepage

**Problem.** The homepage has a beta access request and a conditional
download. Neither creates the visitor's hosted Leverage account.

### Subtasks

1. Add visible Sign up actions to the header and main page content. Both
   open the canonical hosted registration form at accounts.ageoflever.com.
   Keep signup accessible independently of the Mac download and preserve
   the beta request form's purpose. The homepage needs no sign-in action.
2. Update the earlier installer-beta requirement and test that explicitly
   suppresses signup. Exercise both marketing hostnames, desktop and narrow
   layouts, keyboard navigation and the download-unavailable state.
3. Follow a signup through verification and use the same account in the
   public Mac app. Exercise the hosted account page’s Download link. If the
   beta download is unavailable, give the verified visitor the existing
   beta request as a next step. Keep passwords on the existing account service.

**Acceptance.** A visitor can start registration from the homepage without
downloading Leverage or requesting beta access.

## Verification and delivery order

Start with the reproduced provider redirect failure. Follow with the copy
action and the interrupted-login recovery, then native and marketing signup.
Evaluate Docker packaging independently. Rehearse the six onboarding fixes
on a clean Mac with the currently supported runtime and upgrade a
workspace with an interrupted Add. The later Docker-free release has its
own fresh-Mac and live-app acceptance above.
On December 3 the owner approved shipping the six onboarding fixes as
each is ready. The Docker-free runtime is a separate development milestone.
Developers and CI may use Docker to build and package Leverage. An owner
who downloads that future release can open the workspace and build a live
app without installing or running Docker on the Mac.
Record the app build, macOS and provider versions, the failed stage and the
observed outcome. Use disposable accounts and sanitized diagnostics.

The technical baselines are the [release requirements](../first-public-release.md),
[local app bundle](../adr/0004-one-app-bundle-for-the-first-run.md),
[hosted accounts](../adr/0020-hosted-leverage-accounts.md) and
[product requirements](../PRD.md). Runtime research includes
[Docker Desktop installation](https://docs.docker.com/desktop/setup/install/mac-install/),
[Docker Desktop licensing](https://docs.docker.com/subscription-billing/desktop-license/)
[standalone BuildKit](https://github.com/moby/buildkit#quick-start)
[Apple Containerization](https://github.com/apple/containerization)
and [Apple's Linux VM support](https://developer.apple.com/documentation/virtualization/running-linux-in-a-virtual-machine).
