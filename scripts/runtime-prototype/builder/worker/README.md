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
tests on macOS. On Apple’s bash 3.2, the packaging tests supply a bad
team, base and BuildKit archive to both builder packagers and require
each to stop before invoking build or signing tools.

```bash
python3 -I scripts/runtime-prototype/builder/worker/test_export.py
python3 -I scripts/runtime-prototype/builder/worker/test_package.py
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

The cold web run used signed CDHash
`09c1ce2691cf0447c8df2612267ae90f9dd56e0c`, the recovery run used
`a255cf88c6a040aa1de0f221ebc9d6b59a210354`, and a packaging recheck
after explicit shell failure handling used
`71ef1282ce33b00a019c81aed0fdeade37b4ce7f`.
Hashing the base and reading `buildkit.tgz` directly from each sealed ISO
gave the same SHA-256 values on all three packages.

| Sealed input | SHA-256 |
| --- | --- |
| `base.raw.gz` | `a925dfb3c048094b6777b33ab0791d207b6e012adbdd102aa77a668094a95d01` |
| `buildkit.tgz` | `46c7d1799250bd8b31266ed718715ab9d3464bad0455d5bfbe48e2eeb92ca965` |
