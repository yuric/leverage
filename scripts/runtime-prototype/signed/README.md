# Signed hosted-workspace rehearsal

This private Mac package measures whether a Developer ID–signed process can
start the hosted-mode API from its own Linux media and reach it over an
Apple virtualization socket.

## Prepare the inputs

Use the pinned Ubuntu base and PostgreSQL ARM64 archive from the
[workspace rehearsal](../README.md#prepare-artifacts-on-a-build-machine).
On the development machine, build the checkout's API with the dedicated synthetic
release-build UUID used by the fixture. Record the SHA-256 of each transferred archive.

```bash
build_id=32ee0f02-9f12-444d-be47-c70e380ff052
git rev-parse HEAD
git archive HEAD:api | docker build --platform linux/arm64 --provenance=false \
  --build-arg LEVERAGE_SIGN_IN_MODE=hosted \
  --build-arg LEVERAGE_RELEASE_BUILD="$build_id" \
  --tag leverage-api:signed-workspace -
docker image save --platform linux/arm64 -o api.tar leverage-api:signed-workspace
```

In a fresh development guest booted from the same Ubuntu base, run the
following commands and copy the resulting two ARM64 Debian archives to
a new Mac staging folder. The private runtime boots offline. Package
preparation uses Ubuntu's signed indexes and the packaging script checks
the [pinned hashes](debian-packages.sha256).

```bash
sudo apt-get update
sudo apt-get --download-only install --no-install-recommends \
  'containerd=2.2.1-0ubuntu1~24.04.4' \
  'runc=1.3.4-0ubuntu1~24.04.1'
ls /var/cache/apt/archives/*.deb
```

## Package and run

On Apple Silicon, use the existing Xcode toolchain and Developer ID
Application identity. QEMU's `qemu-img` converts the pinned QCOW2 base
at build time. The rehearsal used version 11.1.3. Neither QEMU nor
Lima is needed to launch the package. An initial launch uses system
gzip to expand a new private disk and Virtualization.framework to boot
it. The app's read-only media contains the clean base, PostgreSQL, the
hosted-mode API and package closure. It includes no workspace or permit.

```bash
export LEVERAGE_POSTGRES_SHA256='expected archive hash from the build machine'
export LEVERAGE_API_SHA256='expected archive hash from the build machine'
export LEVERAGE_SIGNING_IDENTITY='your Developer ID Application identity'
scripts/runtime-prototype/signed/package.sh \
  /path/to/verified-base.img /path/to/postgres.tar /path/to/api.tar \
  docker.io/library/leverage-api:signed-workspace /path/to/debs /new/output
```

For a developer rehearsal only, create a separate read-only permit image
using the real Mac ReleaseGate with a local manifest for the fixed
synthetic build UUID above. The fixture uses the same test-only fetch
injection as the Mac unit tests. The public app's online manifest check, revocation and
offline cache are separate gates.

```bash
run=$(mktemp -d)
mkdir "$run/mount"
scripts/runtime-prototype/signed/fixture-permit.sh "$run/permit.iso"
dmg=/new/output/WorkspaceProbe-private.dmg
expected='SHA-256 from the recorded build of this private image'
test "$(shasum -a 256 "$dmg" | cut -d ' ' -f 1)" = "$expected"
team_id='your signing team ID'
requirement="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team_id\""
codesign --verify --strict -R="$requirement" "$dmg"
hdiutil attach -nobrowse -readonly -mountpoint "$run/mount" "$dmg"
app="$run/mount/Leverage Workspace Probe.app"
codesign --verify --strict --deep -R="$requirement" "$app"
codesign -d --entitlements - "$app"
env -i PATH=/usr/bin:/bin "$app/Contents/MacOS/WorkspaceProbe" \
  "$run/workspace" "$run/permit.iso"
hdiutil detach "$run/mount"
```

The guest first attempts to start the stock API without a permit and
checks that the refusal precedes database creation. With the separate
fixture mounted read-only, the API must answer its health call, refuse
the local setup-state read and anonymous board access, and use its restricted
database role for an owner-session lookup. The native host then checks
the actual HTTP health result over virtio. The guest has no virtual
network interface or shared directory. The diagnostic exits after the
guest powers off. It leaves its private synthetic disk under `$run`.
After retaining the status-only receipt, remove that disk with
`rm "$run/workspace/workspace.raw"`. The disk contains the synthetic
database secrets generated for that run. Use the permit ISO created by
the fixture command above as the third disk.

This package exercises a dependency of the proposed runtime. The signed
customer app, notarization, hosted-account exchange, board journey and
approved live-app build and push have their own release acceptance in
[ADR 0032](../../../docs/adr/0032-evaluate-an-app-managed-linux-runtime.md).

The [private guest-backed sign-in rehearsal](../hosted/README.md) builds a
separate variant that opens the actual Mac app against this guest.
