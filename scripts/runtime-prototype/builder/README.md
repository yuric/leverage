# Signed offline static-site builder

This private Mac rehearsal runs the generated static-site build in a
separate Linux guest and returns its OCI archive over virtio.

The host starts Virtualization.framework directly. The guest has no
network interface, host mount, Docker Engine or registry credentials.
Its read-only media holds a synthetic snapshot, the definitions from
Leverage's Swift AppManifest, and BuildKit 0.35.1 with its bundled runc.
The worker stops before the guest returns the result to the host. The
host receives at most 1 MiB for this small fixture and requires a regular
guest shutdown. This is a developer diagnostic under
[ADR 0032](../../../docs/adr/0032-evaluate-an-app-managed-linux-runtime.md).

## Prepare and run

On an Apple Silicon build machine, use the Ubuntu QCOW2 base from the
[workspace preparation](../README.md#prepare-artifacts-on-a-build-machine)
and the Linux ARM64 archive from the
[BuildKit release](https://github.com/moby/buildkit/releases/tag/v0.35.1).
The script checks both hashes. Packaging uses Swift, QEMU's `qemu-img`,
and the usual Developer ID Application identity. Run it from a checkout
whose Mac sources you intend to evaluate.

Packaging uses e2fsprogs 1.47.2 (`debugfs` and `e2fsck`) to mask
`systemd-networkd-wait-online.service` in the pinned Ubuntu image. The
guest has no network device. The packager checks the original and final
unit and the root filesystem before it signs the app. Put the build
tools on the packaging Mac's PATH or set `LEVERAGE_OFFLINE_TOOLS_IMAGE`
to the immutable local Docker image ID containing those versions. The
optional tools container runs offline on the build machine. The two
e2fsprogs utilities are GPL-2 build tools. They stay on the packaging
machine.

```bash
export LEVERAGE_SIGNING_IDENTITY='your Developer ID Application identity'
export LEVERAGE_SIGNING_TEAM='your ten-character team ID'
scripts/runtime-prototype/builder/package.sh \
  /path/to/ubuntu.img /path/to/buildkit-linux-arm64.tar.gz /new/private-output
umask 077
run=$(mktemp -d)
app='/new/private-output/Leverage Private Builder.app'
req="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$LEVERAGE_SIGNING_TEAM\""
codesign --verify --strict --deep -R="$req" "$app"
env -i PATH=/usr/bin:/bin "$app/Contents/MacOS/NativeBuilder" "$run/guest"
python3 -I scripts/runtime-prototype/builder/verify-artifact.py "$run/guest/artifact.tar"
```

The guest checks the three input filenames and the made-up marker in the
excluded file. The Mac verifier requires one Linux ARM64 manifest with
one layer, hashes its config and layer, checks the two allowed files and
checks the uncompressed layer digest and searches the layout and the
full uncompressed layer for the forbidden marker. Extra blobs fail. It prints
the verified manifest digest. Keep the archive for a separate approval
and pusher rehearsal. After the VM has exited, the private disk can be
removed with `rm "$run/guest/builder.raw"`.

A customer-ready builder must still handle real snapshots of both stacks,
resource limits, interrupted builds, artifact retention and cleanup,
approved registry credentials, and the clean supported Mac qualification.

Public qualification covers the packaged worker and pusher, static and
web tasks through the public helper, retained-image recovery, hosting
refusals, installed migration and recovery, background services and
matched resource measurements. It requires clean signed builds on macOS
14.x and 26.5.1 without Docker, including a physical 8 GB M1.

## Rehearse owner approval on a development Mac

After the builder has exited, the local hosting fixture exercises the
workspace approval and the hosting controllers against a disposable
loopback registry. It uses Docker on the development Mac to host these
three test services. The Mac pusher uses the pinned
[Crane Darwin ARM64 archive](https://github.com/google/go-containerregistry/releases/tag/v0.22.1).
Prepare the API image from the same checkout, then pass the retained
archive and that image to the fixture.

The [BuildKit](https://github.com/moby/buildkit/blob/v0.35.1/LICENSE)
and [crane](https://github.com/google/go-containerregistry/blob/v0.22.1/LICENSE)
tools and the [Distribution registry](https://github.com/distribution/distribution/blob/main/LICENSE)
use Apache License 2.0. The PostgreSQL server uses the
[PostgreSQL License](https://www.postgresql.org/about/licence/).
The test script pins both service images by digest. Their base operating
system packages retain their respective licenses.

```bash
docker build -t leverage-runtime-approval:local api
scripts/runtime-prototype/builder/approval/rehearse.sh \
  "$run/guest/artifact.tar" /path/to/go-containerregistry_Darwin_arm64.tar.gz \
  leverage-runtime-approval:local
```

The fixture checks an anonymous upload returns 401, a premature helper
start is refused, the owner's matching approval,
the issued local grant, the actual registry digest and deployment replay.
It asks the service to deploy both an absent image and a second manifest
that really exists. The registry's disposable basic credential covers
that registry. The [production push](../../../docs/beta-setup/runtime-evaluation.md#production-static-site-push-december-4-2026)
was verified separately by a standalone Mac client on a disposable
account. The [task rehearsal](../../../docs/beta-setup/runtime-evaluation.md#a-tasks-own-files-in-the-private-helper-december-4-2026)
later exercised the helper and received a production deploy receipt.
Hosting-side refusal checks remain open.

## Build a task snapshot with the helper

The private helper starts the [signed on-demand worker](worker/README.md)
when it receives a build request. The child takes the reviewed snapshot,
the generated definitions and a new result path. After the child exits,
the helper verifies the OCI layout, retains it by task and digest, and
reports that digest through the ordinary workspace API. Owner approval
precedes the grant. The pusher receives the grant and verified layout.

Build the private helper with its existing compile-time option. The
[managed installer packager](../candidate/README.md#package-on-the-development-mac)
sets the same option when it bundles the builder and crane, and the public
release build (`LEVERAGE_PUBLIC_RELEASE`, which
[`package.py`](../native/package.py) bundles them for) selects the same
backend; neither helper ever uses Docker. If either tool is missing or cannot run, the
build holds with `bundled_image_tools_unavailable`, and the Live app card
and Needs you ask the owner to reinstall Leverage. A retained layout that
no longer verifies is replaced by the next verified build of the same
digest. A helper that stopped during a build or push leaves its folder,
and a push's registry credential, in `hosted/`. The next helper removes
those folders when it starts, before it takes a request.

```bash
LEVERAGE_ONLY=helper swift build --package-path mac -c release \
  --product LeverageHelper -Xswiftc -DLEVERAGE_MANAGED_IMAGE_REHEARSAL
```

Put the helper and the pinned Darwin ARM64 crane 0.22.1 executable under
`Contents/MacOS/`. The signed child belongs at
`Contents/Helpers/Leverage Image Builder.app`. The [worker packager](worker/README.md#package-and-run)
checks its Linux ARM64 tools and bases. The table below records the
crane archive hash. Sign the nested code before signing the enclosing
bundle.

The macOS signed-child integration test verifies the staged Developer ID
signature, architecture and deployment target, snapshots a task, builds
its image and rechecks the retained layout. The adjacent stand-in test
drives a private build through the approved deploy request and verifies
the crane target, P-256 receipt and cleanup.

```bash
LEVERAGE_TEST_PATIENCE=3 \
LEVERAGE_TEST_IMAGE_BUILDER="/path/to/Leverage Image Builder.app" \
LEVERAGE_ONLY=helper python3 -I scripts/swift_test_complete.py \
  --package-path mac --no-parallel -Xswiftc -DLEVERAGE_MANAGED_IMAGE_REHEARSAL \
  --filter 'ManagedHostedImageTests|ManagedImageStorageTests'
```

### Reproduce the earlier operator-run worker

The [production task rehearsal](../../../docs/beta-setup/runtime-evaluation.md#a-tasks-own-files-in-the-private-helper-december-4-2026)
used the socket-backed helper from [PR #319](https://github.com/yuric/leverage/pull/319).
The following staging procedure applies to that revision.

Stage the helper beside the extracted Darwin ARM64 `buildctl` and
`crane` executables in a private directory. Verify the upstream
archives against these SHA-256 hashes before extracting them:

| Release archive | SHA-256 |
| --- | --- |
| [buildkit-v0.35.1.darwin-arm64.tar.gz](https://github.com/moby/buildkit/releases/download/v0.35.1/buildkit-v0.35.1.darwin-arm64.tar.gz) | `69a84f3d350caa927b398a8ff65130b02b28e72e80d083893dea17606682df86` |
| [buildkit-v0.35.1.linux-arm64.tar.gz](https://github.com/moby/buildkit/releases/download/v0.35.1/buildkit-v0.35.1.linux-arm64.tar.gz) | `46c7d1799250bd8b31266ed718715ab9d3464bad0455d5bfbe48e2eeb92ca965` |
| [go-containerregistry_Darwin_arm64.tar.gz](https://github.com/google/go-containerregistry/releases/download/v0.22.1/go-containerregistry_Darwin_arm64.tar.gz) | `2231fc8df8806d20d680ff1225db44e095a55dd6ac1ae8eced4faf4b278b78fb` |

The operator used [Lima 2.3.0](https://github.com/lima-vm/lima/blob/v2.3.0/LICENSE)
with the Apache-2.0 releases of [BuildKit](https://github.com/moby/buildkit/blob/v0.35.1/LICENSE)
and [crane](https://github.com/google/go-containerregistry/blob/v0.22.1/LICENSE).
Use the [Ubuntu 24.04 minimal ARM64 image](https://cloud-images.ubuntu.com/minimal/releases/noble/release-20261105/ubuntu-24.04-minimal-cloudimg-arm64.img)
with SHA-256 `3dc8370d923978d4b610fa7964d1b36ba040eefb43198809ca5bc8ac51777b18`.
Configure Lima with `vmType: vz`, two CPUs, 2 GiB RAM, an 8 GiB disk,
`mounts: []`, both containerd modes disabled, and guest port forwarding
ignored for ports 1–65535. Extract the verified Linux archive's
`buildkitd` and `buildkit-runc` under a private worker prefix. Expose
`buildkit-runc` as `runc` on the service PATH. Launch buildkitd under
`systemd-run --property=IPAddressDeny=any` with these options:

```text
--addr unix:///run/buildkit/buildkitd.sock --group <guest-login-group>
--oci-worker=true --oci-worker-snapshotter=overlayfs --containerd-worker=false
```

The control connection uses Lima's SSH configuration. Add one local Unix
socket forward from the helper's private `hosted/buildkit.sock` to
`/run/buildkit/buildkitd.sock` using SSH's `-O forward -L`. The worker's
systemd unit applied an IP deny filter to the daemon. The rehearsal
checked the worker socket and the absence of Docker executables and the
Docker socket inside the guest. The static definition uses `FROM scratch`
and needs no base-image pull.
Check it with `buildctl --addr unix:///absolute/path/to/buildkit.sock
debug workers`. Keep registry credentials on the Mac. Start the helper
for the disposable workspace. Submit the task’s static-site folder for
review and approve its displayed image digest. Approval authorizes the
helper to push the retained image and start its deployment. Record the
digest independently from the registry and compare the live files with
the task files through the owner’s normal sign-in.

### Recovery when a retained image is lost

The private helper checks the retained image again during push, after the
grant and Start action. A missing or corrupt layout therefore reports
`push_failed`. Retry deploy requests another grant for the same digest and fails again
while the approved bytes are missing. A same-digest rebuild also rejects
a corrupt layout already at that digest. For this diagnostic, preserve
the task's verified image through the receipt. If it is lost, stop the
rehearsal. After Start, use Waive and submit a new task for review and
approval if a replacement is needed.

The public release build now selects the managed backend. The following
recovery cases have not yet passed through the helper and workspace API
of a public build; verify them before a public release ships it.

- Remove the layout, and separately corrupt a layer, after approval and
  before the first grant. Verify that no grant is requested and no Start
  is recorded. Return for rework must allow a new build and approval.
- Repeat after an action has started and the owner requests Retry deploy.
  FR-180 binds Retry deploy to the same digest and approval and disallows
  Return for rework after Start. Verify that recovery preserves any earlier
  live app and requires fresh approval for replacement bytes. A helper
  stop alone cannot implement this transition. The workspace must
  distinguish an already-started action from one awaiting its first grant.
- Interrupt publication of a newly verified layout, then rebuild an image
  whose digest matches a corrupt retained copy. Verify either successful
  recovery through fresh approval or a recoverable stop. A restart must
  never publish unverified bytes or reuse approval for a replacement.

The [runtime decision](../../../docs/adr/0032-evaluate-an-app-managed-linux-runtime.md)
records the fresh-approval requirement.

Also verify these cases before a public release ships this backend:

- After a crash, clean abandoned `crane-config-*`, `docker-config-*`,
  `build-*` and `workers-*` directories before polling. Check that an
  active helper retains its data and that registry credentials are gone.
- Missing packaged tools or an unavailable worker need their own causes
  and recovery messages. Exercise redacted build and push diagnostics
  with output beyond the 1 MiB capture limit.
- Measure disk use for retained layouts and private push copies. Bound
  the space they consume and prune superseded, unreferenced images.
  Preserve approved images and pending cleanups across a backend change.
- Verify offline base pins, network policy for Dockerfile RUN steps,
  worker cache cleanup, removal of task content and concurrent memory
  use on the minimum Mac. Check Unix socket length wherever sockets
  are used to reach a worker.
- Restrict production pushes to the hosting service's HTTPS registry.
  Check configured proxy behavior and the digest under that connection.
- Verify upstream artifacts, sign the tools, include their LICENSE and
  NOTICE files, and fail a public build containing the private rehearsal
  flag.

The next beta also requires the
[frozen review reference checks](../../../docs/first-public-release.md#verify-frozen-review-references-before-the-next-beta).
