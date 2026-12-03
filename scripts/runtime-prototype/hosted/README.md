# Native hosted workspace rehearsal

This private Mac app opens the ordinary hosted sign-in and Task board
against a fresh signed workspace guest.

The production app has no switch for this runtime. The private build
selects it at compile time and refuses compilation with the public
release flag. The memory stores belong to this isolated run. The real
Mac ReleaseGate checks a local manifest for one fixed synthetic build
and the guest receives the record it wrote as read-only media. Account
sign-in, grant issuance, redemption and session revocation use the usual
hosted service. The VM has no network interface or host mount. Its TLS
connection to the account authority crosses virtio. The native server
selects an unused loopback port from LeverageKit's workspace range.

## Build on the development Mac

Follow the [signed diagnostic preparation](../signed/README.md#prepare-the-inputs).
Use its packaging command with `--hosted-app-rehearsal` as the first
argument. The output contains the signed guest app under
`stage/Leverage Workspace Probe.app`. The package's tools, exact-input
hashes and test release UUID apply here as well.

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

Prepare two private files with the disposable account's address and
password. Use an account designated for this rehearsal. Sign-in creates
a separate hosted session. The driver verifies the actual board model,
signs out, and checks that this session has ended. Registration and
password reset are outside the rehearsal.

```bash
umask 077
run=$(mktemp -d)
mkdir "$run/inputs" "$run/home" "$run/support" "$run/tools" "$run/tmp"
ln -s /private/path/to/disposable-email "$run/inputs/email"
ln -s /private/path/to/disposable-password "$run/inputs/password"
app='/new/private-output/Leverage Private Workspace.app'
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$run/home" \
  CFFIXED_USER_HOME="$run/home" TMPDIR="$run/tmp" LANG=en_US.UTF-8 \
  LEVERAGE_SUPPORT_DIR="$run/support" LEVERAGE_TOOL_DIR="$run/tools" \
  LEVERAGE_NOTIFICATIONS=off LEVERAGE_TOKEN_STORE=memory \
  LEVERAGE_PRIVATE_REHEARSAL_INPUTS="$run/inputs" \
  "$app/Contents/MacOS/LeverageApp" >"$run/private.log" 2>&1
```

The driver keeps the board visible for up to 90 seconds. A Mac observer
can create `$run/inputs/observed` after inspecting the window, which
allows sign-out to continue immediately. A successful run exits zero.
The private disk can contain the disposable account identity. Keep its
permissions restricted and remove it after retaining the status-only
receipt. Each run requires a fresh support directory.
