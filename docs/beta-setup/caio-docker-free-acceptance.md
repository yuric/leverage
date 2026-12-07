# Docker-free acceptance of beta.11 on CAIO

The owner's numbered checklist for accepting v0.1.0-beta.11 on the test Mac
CAIO with no Docker, with the read-only check the orchestrator runs for each
step and a receipt template for the result.

This closes two open items of the [beta setup requirements](PRD.md): item 1's
Docker-free release acceptance, and item 3, subtask 3, the clean-Mac
rehearsal of every offered installer.

## What is already known

- Build: v0.1.0-beta.11, commit 858bc1e3, build
  `efa09875-d021-4cfb-8fd1-7c99115a0a6c`.
- Its CAIO stage receipt passed on 2026-12-07 at 08:46:42 UTC. The receipt
  records hosted sign-in reached, Gatekeeper accepting the app, the
  notarization ticket stapled and Docker absent
  (`scripts/caio_release_check.py`, `stage`). That check stops at the sign-in
  screen. Nothing below the sign-in screen has run on CAIO.
- CAIO has no Docker. Its Codex tool is currently set aside, so Install is
  offered for it. The orchestrator restores it later. This checklist asks
  nobody to move any tool.

## How to use this page

The owner sits at CAIO's screen and does the numbered steps. After each one
the owner says "done" and the orchestrator runs that step's "Verified by"
check from another Mac, read-only, over `ssh leverage-rehearsal-caio`. The
orchestrator never types into CAIO's app and holds no password, token or
session. Nothing here asks the owner to disclose a password to anyone.

In the commands, set this once in each SSH session. Quote it, as the folder
name has a space:

```sh
SUPPORT="$HOME/Library/Application Support/leverage"
APP=/Applications/Leverage.app
```

The files the checks read are described in
[Where things live](../DEPLOY.md#where-things-live). `logs/app.log` is the
app's log, `logs/helper.log` is the helper's, and each line begins with a UTC
time, the component and the level, for example `app info: ...`
(`mac/Sources/LeverageKit/Log.swift`). If the app runs from another folder
than `/Applications/Leverage.app`, use that folder and record it in the
receipt.

### Check 0: before anything else

Run it first, and again at the end of each part.

1. Build: `defaults read "$APP/Contents/Info" LeverageBuildID` prints
   `efa09875-d021-4cfb-8fd1-7c99115a0a6c`, and `LeverageSourceCommit` starts
   `858bc1e3`.
2. Signature: `codesign --verify --deep --strict "$APP"` prints nothing and
   exits 0; `spctl --assess --type execute "$APP"` exits 0.
3. Docker absent: none of the paths in `DOCKER_PATHS` of
   `scripts/caio_release_check.py` exists (`/Applications/Docker.app`,
   `/usr/local/bin/docker`, `/opt/homebrew/bin/docker`,
   `/var/run/docker.sock`, and the others it lists), and none of its
   `DOCKER_PROCESSES` runs (`pgrep -x com.docker.backend`,
   `pgrep -x dockerd`, `pgrep -x containerd`,
   `pgrep -x "Docker Desktop"`). Each `pgrep` exits 1.

### What only the owner can do

An agent creates no account and enters no credential. These are the owner's
alone:

- Typing the hosted account email and password at sign-in (step 1.2).
- Signing in to a provider in the provider's own window (step 3.1).
- Entering any API token (step 2.3).
- Creating a disposable hosted account, if the owner chooses one (the
  decision under Part 3).
- Minting a hosting token from an account password (step 3.7).

## Part 1: sign in, add a task, quit and relaunch

Item 1's Docker-free release acceptance, first half.

The public build ships no stand-in tools. The helper reads `LEVERAGE_TOOL_DIR`
only from the environment the app was started with
(`mac/Sources/LeverageHelper/HelperConfiguration.swift`), a Finder launch sets
none, and nothing in the build scripts packages `mac/Tests/StandIns`
(searched in `scripts/build_app.sh`, `scripts/build_mac_release.sh` and
`scripts/runtime-prototype/native/package.py`; the finished disk image was not
opened). So the app offers the owner no stand-in task path. A task reaches Done
only through a builder and a reviewer, which are a provider's tool that is
signed in. Step 1.4 is therefore marked owner-decides.

1. **Open the app.** Open Leverage from Applications. The first launch of a
   downloaded app can show macOS's ordinary "downloaded from the internet"
   prompt; choose Open.
   - Expected: the hosted sign-in screen, with Sign in and Create an account.
     The window never asks for Docker.
   - Verified by: `grep 'app info: Hosted sign-in screen appeared'
     "$SUPPORT/logs/app.log"` has a line at the time the owner opened the
     app; `cat "$SUPPORT/native-build"` prints the build id above;
     `pgrep -x LeverageApp` prints one process; `pgrep -fl "Leverage Native
     Workspace"` shows the workspace running from inside the app bundle.
     Check 0.

2. **Sign in.** The owner signs in with the hosted account the owner already
   has, typing the email and password at CAIO. If the workspace is new, the
   setup assistant opens first; leave it to reach the board.
   - Expected: the Task board tab opens. The side pane's account row shows the
     signed-in email. The helper is running.
   - Verified by: `grep 'app info: the helper started' "$SUPPORT/logs/app.log"`
     has a line after the sign-in time; `grep 'helper info: started, version'
     "$SUPPORT/logs/helper.log"` has a matching line; `pgrep -fl
     LeverageHelper` shows one process. The orchestrator cannot read the
     session, which lives in the login Keychain, and does not try to.

3. **Add a task from the form.** Choose Add task, give it a title such as
   "CAIO acceptance task" and one line of details, and save it. This needs no
   provider login.
   - Expected: the task appears on the board in Backlog (or Ready if the form
     completed its contract). The owner reads its title and column aloud for the
     receipt.
   - Verified by: the owner's reading. Over SSH, only that the app, the helper
     and the workspace are still running (`pgrep -x LeverageApp`,
     `pgrep -fl LeverageHelper`, `pgrep -fl "Leverage Native Workspace"`).
     The local API wants the owner's session, so the orchestrator has no
     read-only way to read the task itself.

4. **Take the task to Done. Owner-decides.** Reaching Done needs a builder and
   a reviewer, which need a provider login that is signed in on CAIO. The owner
   decides which of these to do, and the receipt records the choice:
   - Do it with a provider login the owner signs in (Credentials, Add
     credential, the provider's own sign-in window), then Connect it and let
     the task run to Done. This is the real path and the one this page
     assumes. It cannot be verified end to end over SSH either: the
     orchestrator reads the Done column from the owner.
   - Skip it and record the half of the acceptance that this page can show
     (steps 1.1 to 1.3, 1.5 and 1.6), leaving "complete a stand-in task" open
     on the progress page.
   - Have the orchestrator launch the app over SSH with
     `LEVERAGE_TOOL_DIR` on stand-in tools copied to CAIO. I did not verify
     that the sign-in and Connect screens then work from the GUI. It also hides
     the real tools Part 2 installs, so it would run before Part 2 and never
     inside it.
   - Expected: if done, the task is in Done and its page shows a passed review.
   - Verified by: the owner's reading, plus a `logs/seat-<id>.log` for the
     run (`ls "$SUPPORT/logs"`).

5. **Quit.** Choose Quit Leverage from the Leverage menu and wait for the
   window to close.
   - Expected: the app and its workspace stop.
   - Verified by: `grep 'app info: the helper stopped' "$SUPPORT/logs/app.log"`
     has a line at the quit time; `pgrep -x LeverageApp` and `pgrep -fl
     "Leverage Native Workspace"` print nothing; `lsof
     "$SUPPORT/native/runtime.lock"` prints nothing (nothing holds the
     workspace lock).

6. **Relaunch and read the board.** Open Leverage again.
   - Expected: no second sign-in if the offline lease is valid, or the sign-in
     screen and the same account signs in again. The board shows the same
     workspace, and the task from step 1.3 (or Done, if step 1.4 ran) is where
     it was. The owner reads its title and column aloud.
   - Verified by: a newer `app info: the helper started (process N)` line with
     a different N than before the quit; `pgrep -x LeverageApp` prints a
     different process ID than before; `cat "$SUPPORT/native-build"` still
     prints the build id; `ls "$SUPPORT/native"` still shows `postgres`. The
     task itself is the owner's reading, as in step 1.3. Check 0.

## Part 2: Install each provider's tool

Item 3, subtask 3: rehearse every offered installer on a clean Apple Silicon
Mac. The path is Credentials, Add credential, pick the provider and a name, and
read the missing-tool sheet. The sheet says "{tool} is not installed. Leverage
can install it from {source}." with Install and a selectable command with Copy
command. Choose Install; do not use the copied command.

The helper's own lines, in `logs/helper.log`, are the main evidence. Each
install writes, in this order, with the provider id the owner picked:

```text
helper info: Downloading installer for <id>
helper info: Running installer for <id>
helper info: Finding the executable for <id>
helper info: Checking the installed version for <id>
helper info: Installed executable for <id> passed its version check
```

Any failure writes `helper warning: Installer for <id> failed: ...` or one of
the warnings in `mac/Sources/LeverageHelper/ToolInstaller.swift`, and the
sheet shows Retry install and the manual command
(`mac/Sources/LeverageApp/Credentials/CredentialsCopy.swift`). The tool is
looked for in `$SUPPORT/tools/<id>`, `~/.local/bin`, `/opt/homebrew/bin`,
`/usr/local/bin` and, for OpenCode and Grok, their own folders
(`.opencode/bin`, `.grok/bin`) (`ProviderCatalog.searchFolders`).

For each provider the orchestrator confirms presence and version over SSH by
running the tool's version probe from a login-less shell with an explicit
path, `"$FOUND" --version`, where `$FOUND` is the first existing file among
the folders above. It records the path, the version text and the exit status.

1. **Codex.** Pick Codex, name the login, and choose Install on the sheet.
   Codex's tool is currently set aside, so Install is offered.
   - Expected: Install shows progress, then the sheet moves on to the Codex
     sign-in step. The installer comes from `chatgpt.com/codex/install.sh`
     through `/bin/sh`, with `releases.openai.com` also allowed.
     Cancel at the sign-in step; the owner signs in only if step 1.4 is done
     with Codex.
   - Verified by: the five `helper info` lines above for `codex`; `codex
     --version` at the found path exits 0 and prints a version; the earlier
     rehearsal installed 0.173.0 (`progress.json`, item 3), so a different
     number is noted, not failed.

2. **Gemini (Antigravity).** Pick Gemini. Its tool is Antigravity, `agy`.
   - Expected: the sheet names Antigravity and offers Install from
     `antigravity.google` (`/bin/bash`). After it, the sheet reaches
     Antigravity's own sign-in; cancel there.
   - Verified by: the five lines for `gemini`; `agy --version` exits 0. The
     earlier rehearsal installed 1.5.23.

3. **OpenCode. Owner-decides.** OpenCode runs API tokens, so its sheet is
   reached through Add credential with an API token provider (for example
   OpenRouter), after the owner pastes a token, names it and picks its model and
   spend ceiling; the install check follows the Add request
   (`AddCredentialModel`). The owner must type a token. A made-up string is
   enough to reach the sheet and will fail verification afterwards, but I did
   not verify that the sheet appears before the token is checked. The owner
   decides whether to enter a made-up token, a real one, or to skip. The
   plan's count of API tokens can also refuse the Add. If the owner enters
   a token:
   - Expected: the sheet says OpenCode is not installed and offers Install
     from `opencode.ai/v2/install` (`/bin/bash`; `registry.npmjs.org` allowed).
     After install, the check continues and the token is refused or accepted.
     Remove the credential afterwards from Credentials.
   - Verified by: the five lines with the token provider's id; `opencode
     --version` at the found path (`~/.opencode/bin` or `~/.local/bin`) exits
     0. The earlier rehearsal installed 2.4.4.

4. **Grok. No installer is offered.** The catalog has no installer for Grok
   Build (`api/contract/harnesses/grok.json`, `installer: null`). The sheet
   instead says "Leverage can't install {tool} yet. Install it, and Leverage
   continues on its own." with the manual guidance. This step therefore cannot
   be an Install step, and it is not the one the request describes. The owner
   decides whether to run the vendor's manual command in Terminal at CAIO
   (owner-decides, since it installs outside Leverage).
   - Expected: the sheet shows the manual guidance, with no Install button.
     If the owner runs the manual command, Leverage finds the tool by itself.
   - Verified by: `helper.log` has no `Downloading installer for grok` line;
     `ls ~/.grok/bin/grok` and `~/.grok/bin/grok --version` only if the owner
     installed it manually.

After the four, run Check 0 again. The orchestrator records each tool's
path, version and the outcome in the receipt.

## Part 3: a live app with no Docker on a disposable target

Item 1's Docker-free release acceptance, second half: deploy a live app with
Docker Desktop, the Docker CLI and Docker Engine absent. The requirements are
FR-170 to FR-188 in the [main PRD](../PRD.md#hosted-apps) and the
[Hosted apps PRD](../hosted-apps/PRD.md): the helper asks for no push grant
before the owner's approval (FR-177), the registry's manifest digest is the one
the owner approved (FR-176, FR-178), and a different digest is refused by the
hosting service (`409 digest_mismatch`,
[hosting-api.md](../hosted-apps/hosting-api.md)).

### What it needs

- **The target.** The public build compiles in one hosting service
  (`HostedEndpoints.publicHostingOrigin`), so there is no separate rehearsal
  hosting. The disposable target is one throwaway live app on it: a static site
  from the Imaginarium gallery, with a made-up app name, taken down at the end
  with Remove app. The automated tests never touched a real registry, so what
  ECR and IAM enforce is shown only by the registry reads in steps 3.3 and 3.5
  ([results so far](runtime-evaluation.md#live-app-push-refusals-in-automated-tests-december-5-2026)).
- **The account.** The hosted account signed in on CAIO, with a live apps limit
  of at least one on its plan. Owner-decides: use the account from Part 1, or
  make a disposable account for the whole acceptance (an address that reaches
  no inbox, verified, with the limit, as step 12 of
  [Provisioning order](../../infra/hosted-apps/README.md#provisioning-order)
  did). Creating it is owner-only, and it must be signed in from step 1.2. A
  workspace has one hosted account.
- **A builder and a reviewer.** The app is built by an agent. The owner signs
  providers in (step 3.1). If the review rule that keeps a reviewer off the
  builder's provider is on, two providers are needed. I did not verify the
  rule's effect on this path.
- **Operator side.** A read-only read of the apps account's image registry
  (`aws ecr describe-repositories` and `describe-images`, profile and region as
  in the [infra README](../../infra/hosted-apps/README.md)). It is the
  orchestrator's, not the owner's, and it is not over SSH to CAIO.

1. **Sign in a provider that can build and review. Owner-only.** The owner
   signs in each provider in its own window.
   - Expected: Credentials lists the login as verified, and Connect offers it.
   - Verified by: the owner's reading of the Credentials row; `helper.log` has
     no `helper warning: Installer for <id> failed` line since step 3.1 began.

2. **Send a deployable gallery prompt to Ready.** In the Imaginarium tab, pick
   a static-site prompt whose entry has Deploy a live app, and send it to
   Ready. Which published entries are deployable was not checked for this
   page; the orchestrator reads the catalog first. The work builds in
   `~/Leverage/Imaginarium/<task id>`.
   - Expected: the task runs to In review and passes review, then the Live app
     card reads "Built on this Mac. It goes online when you approve it." with
     an Image digest and Approve deploy and Stop. The owner copies the digest
     into the receipt. Do not approve yet.
   - Verified by: the owner's reading; `ls ~/Leverage/Imaginarium` shows the
     task folder; `pgrep -x crane` prints nothing; `pgrep -x docker` prints
     nothing; the build left lines in `logs/helper.log` such as `helper
     info: work snapshot of task <id> taken` and `helper info: image of task
     <id> built`.

3. **Early push: nothing is sent before approval.** While the card waits for
   approval, the owner leaves it alone for two minutes. The refusal itself,
   Start action refused and no grant, is proven in automated tests (#342), and
   no screen path makes the app attempt one. What CAIO can show is that none
   was attempted.
   - Expected: the card stays at "waiting for approval".
   - Verified by: `logs/helper.log` has no `no push grant for task`, no
     `the image of task <id> was not pushed` and no `task <id> is live` line
     since the image was built; `pgrep -x crane` prints nothing; and the
     operator's read of the apps account lists no new repository under
     `apps/` between the image being built and now. The hosting service
     makes the repository only when it issues a grant
     ([hosting-api.md](../hosted-apps/hosting-api.md)).

4. **Approve the exact digest.** The owner checks the Image digest on the card
   against the one recorded in step 3.2, then chooses Approve deploy.
   - Expected: the card moves to building and deploying, and the checklist
     shows Upload to Leverage, Start the database and Check it answers. It ends
     "Online. Only you can open it." with an Address, and the task is Done.
   - Verified by: the owner's reading; `logs/helper.log` has `helper info: task
     <id> is live` and no `the registry reported another digest`, no `the
     deploy of task <id> failed`; `pgrep -x docker` prints nothing at any
     point; Check 0 with Docker still absent.

5. **The registry holds the approved digest.** The server accepts the hosting
   service's signed receipt only when its digest is the approved one
   (FR-178), so Done already implies a match. The registry read shows it
   independently.
   - Expected: the one image in the app's repository has the digest from step
     3.2.
   - Verified by: the operator's `aws ecr describe-images` on
     `apps/<app id>`, whose `imageDigest` equals the owner's recorded digest.
     The app id is read from the hosting service by the operator; the owner's
     side shows only the address.

6. **Open the address.** The owner opens the app's address from the card.
   - Expected: the static site answers for the owner, who is signed in.
   - Verified by: the owner's reading. The orchestrator does not fetch it,
     since the app is private.

7. **A different digest is refused. Owner-decides.** The Mac gives no way to
   submit another digest, and the grant's ID is not shown on any screen. The
   only live check is a direct call to the hosting control API, not a step of
   the app: the owner mints a hosting token from the account's password
   (owner-only), asks for a push grant for `<digest-a>`, then asks to deploy
   `<digest-b>` for that grant and expects `409 digest_mismatch`. The calls are
   those in [Before any of them](../../infra/hosted-apps/README.md#before-any-of-them),
   steps 2 and 3, with made-up workspace, task and action IDs, a made-up task
   (not the one above) and a password kept in a mode 600 file, never on a
   command line. It creates a second app under the account that must be removed
   afterwards. The owner decides whether to run raw calls against the production
   hosting service. If the owner declines, the receipt records "not run", and
   the refusal rests on #342's automated tests alone
   ([Live-app push refusals in automated tests](runtime-evaluation.md#live-app-push-refusals-in-automated-tests-december-5-2026)).
   - Expected: the deploy call answers 409 with `digest_mismatch`, and
     `describe-images` for that app shows no deployed digest-b.
   - Verified by: the owner reads the status line and error code; the
     operator's registry read. Nothing on CAIO is read.

8. **Take the app down.** On the task's Live app card, choose Remove app and
   confirm it. If step 3.7 ran, also remove its test app.
   - Expected: the card reads "No app left. The app, its database and its
     images were taken down."
   - Verified by: `logs/helper.log` shows no `the app of task <id> was not
     removed`; the operator's read finds no `apps/<app id>` repository for the
     removed app. Check 0.

## Decisions waiting on the owner

| Step | Decision |
| --- | --- |
| 1.4 | How to take the task to Done: a signed-in provider, skip, or an operator stand-in launch. |
| 2.3 | Whether to enter any API token to reach OpenCode's Install, and which. |
| 2.4 | Grok has no Install; whether to run its manual command. |
| Part 3 account | Use the Part 1 account, or make a disposable one. |
| 3.7 | Whether to run raw calls on production hosting for the different-digest check. |

## Receipt

Copy this section into the progress page's record when the run is done,
leave a field blank for anything not run, and write "not run" in it rather than
deleting it. It records two results: [item 1's Docker-free release
acceptance](PRD.md#1-start-leverage-without-a-separate-docker-installation)
and [item 3, subtask 3](PRD.md#3-make-provider-install-work-and-explain-failures).
The progress page keeps them as delivery results in `progress.json`, under
`results."1"` and a new `results."3"`, and in the log of
[item1-progress.html](item1-progress.html). The record carries no home
path, email address or account id: write the account as "the owner's account"
or "a disposable account" and keep any identifier out.

```text
Receipt: Docker-free acceptance of v0.1.0-beta.11 on CAIO
Date and times (UTC):
Run by (owner at the screen) / (orchestrator over SSH):
App build id:                       expected efa09875-d021-4cfb-8fd1-7c99115a0a6c
Source commit:                      expected 858bc1e3
Path of the app that ran:
macOS version / chip:
Check 0 at start:  build [ ]  codesign and spctl [ ]  Docker absent [ ]
Check 0 at end:    build [ ]  codesign and spctl [ ]  Docker absent [ ]

Item 1, Docker-free release acceptance
 Hosted sign-in screen reached (1.1):                  result:
 Signed in, Task board opened (1.2):                   result:
 Task added from the form, title and column (1.3):     result:
 Task to Done (1.4), method chosen:                    result:
 Quit, app and workspace stopped (1.5):               result:
 Relaunch, native-build unchanged, task intact (1.6):  result:
 Live app, early push: nothing sent before approval (3.3):   result:
 Approved image digest (first 12 hex):
 Registry digest equals the approved digest (3.5):     result:
 Task Done and app online (3.4, 3.6):                  result:
 Different digest refused, 409 digest_mismatch (3.7):  result (or not run):
 Docker never present or started during Part 3:        result:
 App taken down (3.8):                                 result:
 Target and account used (disposable or the owner's):
 Owner-decides items and the choice made:
 Unverified or not run, and why:

Item 3, subtask 3, installers on a clean Apple Silicon Mac
 Tool    | Offered Install | Path found | Version | Exit of version probe | Outcome
 Codex   |
 Gemini (agy) |
 OpenCode (via token provider) |
 Grok (manual guidance, no installer) |
 Failed stage and sanitized helper warning, if any:

Result for item 1:  accepted / not accepted / partly (state which half)
Result for item 3, subtask 3:  accepted / not accepted / partly
Owner's sign-off (the owner writes it):
```
