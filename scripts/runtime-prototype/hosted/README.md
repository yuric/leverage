# Hosted sign-in with the managed Linux guest

This private Mac app opens the ordinary hosted sign-in and Task board
against a fresh signed workspace guest.

The production app has no switch for this runtime. The private build
selects it at compile time and refuses compilation with the public
release flag. The memory stores belong to this isolated run. The real
Mac ReleaseGate checks a local manifest for one fixed synthetic build
and the guest receives the record it wrote as read-only media. Account
sign-in, grant issuance, redemption and session revocation use the usual
hosted service. The VM has no network interface or host mount. Its TLS
connection to the account authority crosses virtio. The guest-backed server
selects an unused loopback port from LeverageKit's workspace range.

## Build on the development Mac

Follow the [signed diagnostic preparation](../signed/README.md#prepare-the-inputs).
Use its packaging command with `--hosted-app-rehearsal` as the first
argument. The output contains the signed guest app under
`stage/Leverage Workspace Probe.app`. The package's tools, exact-input
hashes and test release UUID apply here as well.

Packaging uses e2fsprogs 1.47.2 (`debugfs` and `e2fsck`) to mask
`systemd-networkd-wait-online.service` in the pinned Ubuntu image. The
guest has no network device. The packager checks the original and final
unit and the root filesystem before it signs the app. Put the build
tools on the packaging Mac's PATH or set `LEVERAGE_OFFLINE_TOOLS_IMAGE`
to the immutable local Docker image ID containing those versions. The
optional tools container runs offline on the build machine. The two
e2fsprogs utilities are GPL-2 build tools. They stay on the packaging
machine.

Use the same Developer ID Application identity and its 10-character team
ID to stage the outer app in a new private directory.

```bash
export LEVERAGE_SIGNING_TEAM='your ten-character team ID'
scripts/runtime-prototype/hosted/stage-app.sh \
  '/path/to/guest-output/stage/Leverage Workspace Probe.app' /new/private-output
```

Create the private disk image from that app and verify its recorded hash
before attaching it read-only. The rehearsal image has no Apple
notarization ticket.

```bash
scripts/runtime-prototype/hosted/disk-image.sh \
  '/new/private-output/Leverage Private Workspace.app' /new/private-workspace.dmg
```

## Run with an authorized disposable account

Use private files for a designated disposable account's address and
password, and select the expected Developer ID team. The driver submits
the ordinary sign-in model. The Accessibility observer checks the
rendered form and the synthetic task title inside the app’s windows. The driver creates one
synthetic Ideas task, verifies it in the API and board model, signs out,
checks the issued session and waits for a clean guest shutdown.

```bash
set -euo pipefail
dmg=/path/to/private-workspace.dmg
expected='SHA-256 from the recorded private build'
test "$(shasum -a 256 "$dmg" | cut -d ' ' -f 1)" = "$expected"
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --verify --strict -R="$requirement" "$dmg"
mountpoint=$(mktemp -d)
hdiutil attach -readonly -nobrowse -mountpoint "$mountpoint" "$dmg"
trap 'hdiutil detach "$mountpoint"' EXIT
scripts/runtime-prototype/hosted/check-app.sh \
  "$mountpoint/Leverage Private Workspace.app" /private/account-email \
  /private/account-password /new/private-evidence
```

The toolchain and Accessibility access are for this developer check. The
private debug app requires an explicit support directory and creates its
own subdirectory. It keeps fixture state separate from public release
records. The checker removes the disposable guest disk after the app
exits. The signed app records the clean package source and nested input hashes.
The checker records the mounted image, signatures and observer hashes in
its evidence directory. Pass `--quit-after-board` before the app path
to exercise ordinary AppKit Quit after the visible fixture card. The
checker requires confirmed revocation and a clean guest exit in both
modes. If observation times out, it requests AppKit Quit and waits
before ending the private process group. Only the three status files `provenance`,
`accessibility-receipt` and `board-receipt` are retained for sharing.
Inputs, credential links, application logs and the guest disk live in
a separate temporary directory that the checker removes on exit. Quit lets an in-flight sign-in finish and revokes
its session before stopping the guest. A timed-out process records that
revocation could not be confirmed.

The build uses a one-time permit snapshot for a synthetic manifest,
memory-only sessions, and the debug account and board models without a
subscription or hosting client. The checker deletes the single-boot
guest disk. See [ADR 0032](../../../docs/adr/0032-evaluate-an-app-managed-linux-runtime.md)
for the remaining customer acceptance.

## Verify a task survives a private reopen

Use the same signed diagnostic and disposable account files. Pass a fresh
evidence directory to `check-reopen.sh` in place of `check-app.sh`. It creates
one private guest disk, checks the first window by PID, and sends ordinary
Quit. The app writes a checkpoint only after proving its session was
revoked and the guest stopped cleanly. A second app and VM process reopen
the disk and EFI store, authenticate again, and compare the original task
UUID, title and complete task history before writing any task. The second
window must show the same card. Each launch reads the board again before
signing out. The checker compares the measured event sequence and task
count to verify that reopening wrote no tasks. The evidence directory
keeps the sanitized receipts, task checkpoint and file identities. The
writable disk, EFI store, lock, per-boot permit files and app support use
a separate mode-0700 `/private/tmp/lv-private-reopen.*` directory. The
checker removes it on normal exit or a catchable interruption. A host
crash or `SIGKILL` can leave that private directory behind. Remove the
interrupted run's directory after its app and guest processes have
stopped. The directory contains disposable guest database credentials.

The durable modes are private to this diagnostic. They reuse one locked
support directory and the guest's private database configuration, with a
new permit and endpoint per boot. Reopen consumes the completed checkpoint
and recreates it only after another successful shutdown. Missing or foreign
state is refused. The guest verifies that PostgreSQL closed cleanly before
starting it again. Hosted sessions and leases stay in memory. Both runs
confirm their own sign-out. The default `check-app.sh` still boots fresh
state and removes its disk after one run.
