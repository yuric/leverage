# Grok Install on CAIO for beta.13

The owner's checklist for the Grok step of accepting v0.1.0-beta.13 on the
test Mac CAIO, where Add credential now offers Install for Grok Build. It
replaces only step 4 of Part 2 of the
[beta.11 acceptance](caio-docker-free-acceptance.md), which stays as it was
for that build; every other step there applies to beta.13 unchanged.

## What changed since beta.11

- beta.11 had no installer for Grok Build, so its sheet said "Leverage can't
  install Grok Build yet" and offered no Install button.
- beta.13 installs Grok Build itself, without xAI's script
  (`api/contract/harnesses/grok.json`, installer kind `binary`). The helper
  reads the current version from `https://x.ai/cli/stable` and downloads the
  program `grok-<version>-macos-aarch64` from x.ai only: a redirect within
  x.ai is followed, and one to any other host is refused.
  It runs nothing until `codesign --verify --strict` accepts the program
  as signed by X.AI Corporation (team 5Y6N3AJ54S) and notarized by Apple.
  Then it moves the program to `~/.grok/bin/grok` in one rename and checks
  that `grok --version` names the version x.ai gave
  (`mac/Sources/LeverageHelper/ToolInstaller.swift`).
- The helper writes only `~/.grok/bin/grok`. The copied manual command is
  still xAI's documented `curl -fsSL https://x.ai/cli/install.sh | bash`,
  which does more than Install; do not use it in this step.

## Before the step

Before the owner starts, an agent checks over SSH that Grok Build is absent
from `~/.grok/bin`, `~/.local/bin`, `/opt/homebrew/bin` and
`/usr/local/bin`, and records what it found. If Grok Build is present, Install
is not offered, and the step is recorded as "present; not installed by
Install".

## Step 4 for beta.13: Grok, Install offered

1. In Credentials, choose Add credential, pick Grok, and name the login.
   - Expected: the sheet reads "Grok Build is not installed. Leverage can
     install it from x.ai." with Install and the command
     `curl -fsSL https://x.ai/cli/install.sh | bash` with Copy command.
2. Choose Install.
   - Expected: Install shows progress, then the sheet moves on to the Grok
     sign-in check. The download is about 190 MB.
   - Verified by: `logs/helper.log` holds, in this order:

     ```text
     helper info: Downloading installer for grok from https://x.ai/cli/stable
     helper info: Running installer for grok
     helper info: Downloading grok <version> from https://x.ai/cli/grok-<version>-macos-aarch64
     helper info: Downloaded https://x.ai/cli/grok-<version>-macos-aarch64: <bytes> bytes, sha256 <hex>
     helper info: grok <version> is signed by team 5Y6N3AJ54S and notarized
     helper info: Installed grok <version> as ~/.grok/bin/grok
     helper info: Finding the executable for grok
     helper info: Checking the installed version for grok
     helper info: Installed executable for grok passed its version check
     ```

   - Verified by, over SSH: `~/.grok/bin/grok` is a file, not a link;
     `~/.grok/bin` holds no `agent` or `gork`; `~/.zshrc` has no
     `grok installer` block;
     `GROK_DISABLE_AUTOUPDATER=1 "$HOME/.grok/bin/grok" --version` names
     the version in the log; `codesign -dv ~/.grok/bin/grok` names
     TeamIdentifier 5Y6N3AJ54S; `shasum -a 256 ~/.grok/bin/grok` matches the
     log's sha256.
3. Do not sign in to Grok in this step. The Grok sign-in check is a later
   owner step.

If Install fails, the sheet shows Retry install and the manual command, and
`logs/helper.log` holds a `helper warning:` line naming the address and the
reason: an HTTP status (x.ai's CDN challenge answers 403 or 503), a
redirect to a host other than x.ai, a version answer that is not a version, a signature that does not
name team 5Y6N3AJ54S, or a version that does not match. Record the line and
stop the step; do not run the manual command.

## Receipt

```text
beta.13 Grok Install on CAIO, <date>
Before: Grok Build absent | present at <path>
Sheet: Install offered from x.ai: yes | no
Install: finished | failed: <helper warning line>
Version: <version>   sha256: <hex>   size: <bytes>
~/.grok/bin/grok: file | link   agent/gork made: no | yes   ~/.zshrc block: no | yes
codesign TeamIdentifier: <team>
```
