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
that registry. The [production scoped push](../../../docs/beta-setup/runtime-evaluation.md#production-scoped-static-site-push-december-4-2026)
was verified separately by a standalone Mac client on a disposable
account. The shipping helper, hosting-side refusal checks and the
production deploy receipt remain unverified.
