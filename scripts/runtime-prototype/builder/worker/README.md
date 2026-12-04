# On-demand Mac image builder

A signed Apple Silicon child builds a supplied Hosted apps snapshot in a fresh
Linux guest. Both inputs are read-only virtiofs shares. The guest has two
vCPUs, 2 GiB of memory, an 8 GiB sparse boot disk and a 2 GiB output disk.
It has no network or socket device. BuildKit 0.35.1, its buildctl and runc,
and the pinned ARM64 Node and Lambda Web Adapter base layers are on signed
media. A web build whose npm dependencies require a download fails offline.

The guest exports an OCI layout to its private disk, powers down and returns
a bounded sequence of files on the output disk. The Mac reads that disk as
data, validates the record lengths and names and creates ordinary files in
private staging. It publishes the result by an exclusive rename. The caller
must verify the OCI descriptors, blobs, platform and digest before retaining
the image or requesting approval. The pusher and registry grant stay outside
the guest.

## Package and run

On an Apple Silicon packaging Mac, select the same Developer ID Application
identity and team used for the enclosing app. Supply the
[masked Ubuntu base](../README.md#prepare-and-run), its pinned BuildKit
Linux ARM64 archive, and a directory with the two OCI layouts named
`nodebase` and `adapter`. The required ARM64 manifests and corresponding
multi-platform index references are in [package-bases.py](package-bases.py).
The packager verifies the base, tool archive, ARM64 manifests and all their
referenced blobs before signing. Use the generated Dockerfile and ignore file
from the helper's AppManifest in the definitions directory.

```bash
export LEVERAGE_SIGNING_IDENTITY='your Developer ID Application identity'
export LEVERAGE_SIGNING_TEAM='your ten-character team ID'
scripts/runtime-prototype/builder/worker/package.sh \
  /path/to/base.raw.gz /path/to/buildkit-linux-arm64.tar.gz /path/to/base-layouts \
  "/new/output/Leverage Image Builder.app"
app="/new/output/Leverage Image Builder.app"
env -i PATH=/usr/bin:/bin "$app/Contents/MacOS/ImageBuilder" \
  /path/to/filtered-snapshot /path/to/generated-definitions /path/to/new-result
```

Stage the signed child under `Contents/Helpers/Leverage Image Builder.app`.
A successful invocation creates `new-result/metadata.json` and
`new-result/export/`. Existing results are refused. A snapshot lock refuses a
duplicate in-flight build. A separate per-user lock serializes VM use. The
worker checks a 30-minute deadline and stops on termination or loss of its
parent. The next invocation reclaims disks left by a hard kill under the
same lock. Signing and packaging run on the build Mac. Running a build uses
the signed child, Virtualization.framework and the system zlib.

The output reader tests include malformed lengths, duplicate names, escaping
names, missing required files and an incomplete close marker. CI compiles
the child against the macOS 14.0 ARM64 deployment target and runs those
tests on macOS.

```bash
python3 -I scripts/runtime-prototype/builder/worker/test_export.py
```

## December 4, 2026 measurements

On a 96 GiB M3 Ultra running macOS 26.5.1 (25F80), the signed child
occupied 399,464 KiB. Apple's `lipo` reported ARM64 and `vtool` reported
a macOS 14.0 deployment target. One cold offline web build took 49.97 s
through guest exit and publication of its result. The layout contained ten
layers. A fresh static build after recovery from a killed worker took
43.81 s and produced one layer. The helper's OCI verifier accepted both
manifests. The snapshots were supplied after packaging. Each image
contained its task files and omitted the test's `.env`.

A second simultaneous invocation against the same snapshot was refused.
A missing COPY input failed without publishing a result. SIGTERM stopped
a running VM service and removed its disks. SIGKILL stopped another
running VM service. The next build reclaimed its scratch disk and left
no guest disk after success. These measurements exclude the workspace
and pusher. Customer release signing and notarization of an enclosing
app, operation on an 8 GB M1, and execution on macOS 14.x still require
separate checks.
