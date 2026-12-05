# Installed managed workspace candidate

This private Developer ID build opens the normal Mac app, sign-in and Task
board from Finder. It uses a separate application identifier and Keychain
account. On first launch it prepares a sparse 8 GiB disk under
`~/Library/Application Support/Leverage Managed Candidate`. Subsequent
launches of the same build reopen that disk. Each guest gets two virtual
CPUs and 2 GiB of memory. Quit stops the helper, the workspace services
and the guest. After an unexpected exit, the next launch removes abandoned
writable container snapshots for its four stopped services and reopens
the same PostgreSQL directory.

## Package on the development Mac

Start with the [masked Ubuntu base and offline packages](../hosted/README.md#build-on-the-development-mac)
and the recorded PostgreSQL arm64 archive from the signed guest media.
The packager checks the base, archive and Debian packages against the
recorded hashes. It builds the current hosted API image with a new build
ID. Docker, Swift, Xcode and the Developer ID Application signing
identity are required on the packaging Mac.

```bash
export LEVERAGE_SIGNING_IDENTITY='your Developer ID Application identity'
scripts/runtime-prototype/candidate/package.sh \
  /path/to/base.raw.gz /path/to/postgres.tar /path/to/packages /new/output
```

To include a signed image builder and crane, append the path to the
same-team `Leverage Image Builder.app` and the pinned crane v0.22.1 Darwin
arm64 archive. The packager then builds the helper with the
[bundled image builder](../builder/README.md#build-a-task-snapshot-with-the-helper)
and crane instead of Docker. It also needs the hosting service's public
receipt keys, so that the guest API can check each deploy receipt.
Copy them from the hosting service's [`GET /v1/keys`](../../../docs/hosted-apps/hosting-api.md#public-keys)
into a file in the API's `LEVERAGE_HOSTING_KEYS` format: a JSON object of
key ID to PEM public key ([Hosted apps](../../../docs/DEPLOY.md#hosted-apps)).

```bash
export LEVERAGE_HOSTING_RECEIPT_KEYS_FILE=/path/to/receipt-keys.json
scripts/runtime-prototype/candidate/package.sh \
  /path/to/base.raw.gz /path/to/postgres.tar /path/to/packages /new/output \
  "/path/to/Leverage Image Builder.app" /path/to/go-containerregistry_Darwin_arm64.tar.gz
```

[receipt-keys.py](receipt-keys.py) accepts one or two keys, the current
and during a rotation the next, named `hosting-p256-N`. Each value must be
a single uncompressed P-256 public key in PEM. It refuses anything else,
such as a private key, another curve, a third key, the same key twice or
text around the key. It writes the accepted keys to the signed guest media
and prints each key ID with the SHA-256 of its public key. Compare them with
`GET /v1/keys` before signing. Setting the file without the image builder
and crane stops the packager.

### Rotate a receipt key

A packaged installer verifies receipts only with the keys on its signed
media. Follow the hosting service's [rotation steps](../../../infra/hosted-apps/README.md#rollback-and-teardown).
Once the next key's stack is deployed with `KeyStatus=next`, package a new
installer with both the current and next public keys. Switch the service's
signing key only after installed managed workspaces have that build.
Package without the retired key once the service no longer signs with
it. Keep it enabled until no supported installer carries it.

## Open on the staging Mac

Open `Leverage-managed-candidate.dmg`, copy `Leverage Managed Candidate.app`
to a separate folder and open it. The installed app needs only macOS
system programs and Virtualization.framework. Its signed manifest grants
this build up to seven days of staging use. The Mac ReleaseGate writes the
permit, which the guest reads through a dedicated read-only directory.
The Rails image has the matching build ID and checks the permit itself.
The normal hosted sign-in and workspace grant checks still apply.

The VM has no NIC. Rails reaches its fixed hosted account authority over
a virtio socket. The API listens through the guest bridge on a loopback
port in the Mac app's normal workspace range. It keeps the connection open
through the API’s 30-second idle polls. A separate host-only virtio socket
synchronizes the guest clock before PostgreSQL starts, on Mac wake and
every ten seconds. If the guest loses that clock, it stops. The sweep uses the restricted
database role. The daily backup writes to the separate `backups` folder
under the candidate's support directory.

The guest disk belongs to its first build. A different build refuses it
until a compatible migration and verified backup can establish ownership.
The installed beta and its updater keep their existing Compose workspace.
For staging on an account that already used another candidate, preserve its
closed support folder before testing another fresh installation.

If the Mac or the app stops abruptly during the first setup, reopen the
candidate. If it shows “Leverage could not start,” choose **Try again**.
If setup still fails and this candidate has never reached sign-in or Task
board, quit it. In Finder, choose Go > Go to Folder and enter
`~/Library/Application Support`. Rename `Leverage Managed Candidate` to
an unused name such as `Leverage Managed Candidate interrupted setup`.
Reopen the same signed app. It creates a fresh disk and keeps the
interrupted disk and its `logs/app.log` in the renamed folder. If this
candidate has previously opened a workspace, keep its folder in place
and provide the app log to the staging maintainer for recovery.

This private image has no notarization ticket. The public release decision
and the clean 8 GB M1 and macOS 14 checks are tracked in
[ADR 0032](../../../docs/adr/0032-evaluate-an-app-managed-linux-runtime.md#acceptance-before-a-default-changes).
