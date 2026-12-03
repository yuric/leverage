# Docker-free runtime measurements

These December 2, 2026 component tests compare ways to run the workspace and
build a live app on Apple Silicon without asking the owner to install Docker.

The [proposed decision](../adr/0032-evaluate-an-app-managed-linux-runtime.md)
records the candidate and release gates. The current public build continues
to require Docker Desktop.

## Test context

- Apple Silicon arm64, macOS 26.5.1 (25F80), 96 GiB RAM and hardware
  virtualization available. This is a shared development machine. Docker
  Desktop was already running. Its other workloads, disk and daemon were
  untouched. The product's documented development and Swift package floor
  is macOS 14. Public compatibility is the combination actually rehearsed.
- Installed Leverage 0.1.0 build 138 occupied 213,564 KiB (208.6 MiB),
  including a 145,332 KiB (141.9 MiB) API archive. Installed Docker
  Desktop 4.85.0 occupied 2,202,852 KiB (2.10 GiB), excluding VM state.
  These are allocated `du -sk` sizes. Docker client and engine were
  29.6.2 and Compose was 5.3.1. The pinned PostgreSQL image is
  17.12-trixie for Linux arm64; Docker inspect reported 165,890,861
  bytes. Docker inspect reported 150,180,544 bytes for the cached
  development API's arm64 image, and image ls reported 629 MB for that
  tag. These image reporting fields have different scopes and should
  be kept separate from physical installed application sizes.
- The warm-image, fresh-volume comparison stack used the cached
  `leverage-api:beta-setup-efe0e71c`, the repository Compose files,
  distinct project/environment/backup paths and Docker-selected
  loopback port. `compose up --no-build --pull never --wait` took
  9.67 s; a following `GET /v1/health` returned HTTP 200. Immediately
  after boot, working sets were API 118.3 MiB, PostgreSQL 48.11 MiB,
  sweep 104.8 MiB and backup 101.1 MiB, or 372.31 MiB combined.
  A second spot sample was within 0.2 MiB total and the empty stack
  DB used 70,096 KiB. These samples exclude the host application,
  other containers and VM-wide overhead. They are neither peak nor
  steady idle measurements. No clean download or hosted-sign-in
  startup was timed.

## Native PostgreSQL component

- Existing Homebrew PostgreSQL 17.10 arm64 (78,480 KiB installation)
  initialized a throwaway private cluster in 0.90 s, started in
  0.12 s and stopped in 0.31 s. No TCP listener was configured. The
  postmaster alone showed 24,112 KiB RSS at both start and end,
  which omits child processes and does not represent peak or a full
  workspace runtime.
- Loaded repository `api/db/structure.sql` and added 1,000 synthetic
  rows. A manually granted disposable cluster-wide API role inherited event
  SELECT/INSERT and lacked event UPDATE/DELETE and database CREATE.
  A DELETE statement received PostgreSQL's permission denial. A
  custom dump (192 KiB) took 0.16 s and restore 0.37 s. Both databases
  retained 1,000 rows with sum 500,500 after a forced transactional
  DDL failure. The two-database cluster occupied 77,868 KiB.
- A second probe created a disposable development workspace on the
  existing Linux arm64 Compose stack using the local owner setup call.
  The source event log replay and audit passed for 1 workspace and 15
  events. The repository's custom-format `pg_dump` flags produced an
  896 KiB archive, which restored into native PostgreSQL staging in
  0.23 s. The canonical hashes of all 15 event rows matched across
  PostgreSQL, using UTC explicitly and JSONB encoding. A deliberately
  failed transactional ALTER TABLE rolled back in staging. Both
  staging and source hashes still matched afterward, and source event
  replay and audit passed again. An earlier comparison using raw JSON
  failed. With PGTZ=UTC and ordered JSONB event rows the hashes
  agreed. The raw difference was not retained, so its cause is unknown.
  The staging restore used `--no-owner --no-privileges`. The denied DELETE
  was a separate experiment, not a test of restored grants. No Rails
  migrations or Rails replay ran on staging. This probe did
  not exercise app cutover, hosted binding or device session renewal.
- This demonstrates the PostgreSQL primitives. Repository Ruby was
  never executed on the host. The lockfile lists arm64-darwin and
  Darwin builds of pg, nokogiri and prism. The bundle still needs a
  pinned Ruby 4.0.10 build, native gems including bcrypt, bootsnap
  and puma, relocatable PostgreSQL/tools and validation of dylib
  loading, signing, and operation on the actual minimum macOS.
- Existing Compose entrypoint binds hosted mode and build identifier
  through /etc marker files, validates the release permit and
  existing backup before migration. Backup and migrations use the owner
  role. API and sweep switch to leverage_api only when
  `LEVERAGE_API_DB_PASSWORD` is configured. A native bundle
  needs to preserve those boundaries, private data paths, a
  loopback-only API, startup order and supervised shutdown. Native
  Ruby/PostgreSQL would still need a Linux builder guest for
  Hosted apps. Two runtime paths means two independent update and
  support surfaces.

## App-managed Linux VM component

- Lima 2.3.0, using Apple Virtualization.framework, booted an
  isolated Ubuntu 24.04.5 minimal arm64 guest with kernel
  6.8.0-147, 2 vCPU, 2 GiB assigned RAM and an 8 GiB sparse disk.
  The 223,870,976-byte image matched Lima's pinned SHA-256
  `3dc8370d923978d4b610fa7964d1b36ba040eefb43198809ca5bc8ac51777b18`.
  Timed to first SSH readiness from that local image, 14.73 s.
  A bounded single-threaded download timed out with 131,072,000
  bytes after 60 s. Eight verified HTTP byte ranges completed in
  7.79 s on the same link, a one-off engineering measurement.
  Three additional fresh instances reached readiness in 12.29 s,
  11.24 s and 8.29 s. The first instance failed SSH readiness for
  the full 70 s when restarted after a forced stop. Two normal
  warm restarts reached SSH in 5.94 s and 5.93 s. Recovery after an
  unclean stop is a release gate.
- Immediately after the first boot the guest had 231 MiB used of
  1,958 MiB reported by Linux. Its root filesystem showed
  562,663,424 bytes used and the host allocated 624,996 KiB
  (610.3 MiB) for its VM disk. The Lima process RSS was 130,448
  KiB. One additional Virtualization XPC process showed 778,416
  KiB RSS at the same moment. There are other VMs on this machine,
  so the XPC number is an indicative observation only. There were
  no host mounts, Docker/Engine, containerd, or forwarded ports
  apart from loopback SSH in this minimal VM.
- Lima's VZ driver supports macOS 13 onward. A bundled direct VZ
  implementation needs Apple's virtualization entitlement and a
  signed supervisor. The CLI 1.7.1 and library 0.58.0 manifests declare macOS 15,
  while their READMEs specify macOS 26 for supported use. Neither
  covers macOS 14. Sign the process creating the VM with
  `com.apple.security.virtualization` and verify its effective
  entitlements in the notarized prototype. Sources:
  [Lima VZ](https://lima-vm.io/docs/config/vmtype/vz/),
  [Apple virtualization entitlement](https://developer.apple.com/documentation/virtualization/adding-the-virtualization-entitlement-to-your-project?changes=l_5),
  [CLI manifest](https://github.com/apple/container/blob/1.7.1/Package.swift),
  [CLI requirements](https://github.com/apple/container/blob/1.7.1/README.md),
  [library manifest](https://github.com/apple/containerization/blob/0.58.0/Package.swift),
  [Apple Containerization](https://github.com/apple/containerization/blob/0.58.0/README.md).
- To reuse the pinned Linux API and PostgreSQL images while meeting
  Docker-free acceptance, install an OCI runner such as containerd
  with runc (or package equivalent supervision) in the managed VM,
  rather than putting Docker Engine in it. Replace Compose startup
  and network wiring without changing image contracts. Keep the workspace runner in its own guest and run BuildKit
  in a second on-demand guest. Give the builder independent resource
  quotas, no workspace network route or shared workspace mounts, and
  no helper tokens or release permit.
  Budget image imports, guest and kernel updates, resize and
  recovery, build cache and backups outside the VM disk.
- The plain VM only proves startup. No release image was imported
  into it and no public workspace was launched.

## Hosted apps and migration gates

Existing implementation uses the Buildx manifest digest rather than the
image ID, and sends the digest to Leverage's API before approval.
`HostedApps` checks that the grant and registry report the approved digest,
and the hosting service checks the expected digest before starting the
deployment. A replacement builder must stage an image without pushing it,
and a separate pusher must use only grant credentials with the same
repository, immutable tag, expiry and cleanup semantics. Verify the
registry digest and manifest independently, including a wrong-digest
rejection before deploy. Standalone BuildKit can export an OCI layout.
Skopeo exposes a fail-closed digest-preserving copy option; Crane can
push a direct OCI layout, with a caller-side digest check. Sources:
[BuildKit](https://github.com/moby/buildkit/blob/master/README.md),
[Skopeo copy](https://github.com/containers/skopeo/blob/main/docs/skopeo-copy.1.md),
[Crane push](https://github.com/google/go-containerregistry/blob/main/cmd/crane/doc/crane_push.md).

### Standalone build and push probe

BuildKit v0.35.1 (revision `412cc86`) ran a native OCI worker inside a
disposable Ubuntu guest with Docker CLI, Engine and containerd absent.
The official arm64 release archive was 87,101,199 bytes
(SHA-256 `46c7d1799250bd8b31266ed718715ab9d3464bad0455d5bfbe48e2eeb92ca965`).
The packaged `buildkit-runc` needed a guest-local `runc` alias on the
worker PATH; the first worker startup without this alias failed. Crane
v0.22.1 came from the 14,831,376-byte official archive
(SHA-256 `898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110`).
The installed guest subset (buildkitd, buildctl, runc, Crane) occupied
129,816 KiB. [BuildKit release](https://github.com/moby/buildkit/releases/tag/v0.35.1),
[Crane release](https://github.com/google/go-containerregistry/releases/tag/v0.22.1).

Used the existing static-site Dockerfile and generated ignore patterns
against a synthetic site. Builds ran entirely inside the VM. The layer
contained the intended page and excluded synthetic dot-file and
environment fixtures. The 0.096 s build exported a local, single
`linux/arm64` OCI manifest with digest
`sha256:928733ef1efe0a310b8b4a3128651e1e1160787727219891fd321db64416f546`.
After stopping BuildKit, the tag was absent from a loopback-only
disposable registry (404). Crane independently pushed the stored layout
in 0.003 s. The registry's reported digest and independently computed
digest of its returned manifest both matched the recorded digest.
This exercised artifact separation, not the Leverage approval and
scoped-auth path. It used only a static site and a local unauthenticated
registry. Expected speed on a real build or registry cannot be inferred.
At the end of the probe the guest reported 319 MiB used, including
unpacked files; the host showed 769,812 KiB allocated for the guest
disk. This includes temporary archives and is not an installed package
measurement.

A separate static build/push repeated successfully with layout storage
under guest `/var/tmp`. Its index was still available after graceful
VM restart. The first warm restart cleared the earlier layout under
guest `/tmp`. Use a private durable store for a pending approval, and
retain the approved artifact rather than relying on a rebuild. The
repeated build had a different manifest digest.

The existing hosting suite also passed in an isolated, network-disabled
container (159 runs, 7,681 assertions). Its stand-in test specifically
refuses an absent image and a grant/digest mismatch. Those controls were
tested separately from the guest pusher.

Before choosing a runtime, build a signed arm64 prototype with pinned
dependencies and measure exact beta and candidate on the same idle Mac.
Record installer and installed size, downloaded bytes, fresh and warm
time to interactive Task board, peak and steady idle memory and CPU, and
allocated disk growth under DB writes, builds and guest updates. The
component measurements above are instrument baselines only. For the
next prototype, start with a managed VZ workspace guest and separate builder because it can
reuse the existing workspace images and support the builder observed
here. Measure the native bundle comparison before choosing a runtime.
No option has met the full acceptance bar.

Use a populated disposable workspace for migration: stop writes, verify
the source log, take a PostgreSQL dump, leave the source volume intact,
reserve a staging target, restore and secure role privileges, run schema
checks, migrations and log verification before switching the workspace
endpoint. Existing restore also handles transaction-ID ownership,
short-lived device sessions, and step repair. Prove retry if Docker is
stopped, preserve source recoverability after failure, keep hosted
binding and prove offline expiry, then rehearse actual rollback. Exercise
sweep, daily backup and restore, signed release permit and offline unlock
after shutdown and relaunch. The final end-to-end gate requires a
supported clean Mac with Docker Desktop, CLI and Engine absent, plus a
disposable hosting account and registry under the real scoped grant.
Prove a static and Node image, pre-approval push refusal, matching
registry digest, different-digest refusal and working live app. A
workspace-only SQLite rewrite or remote upload of work would be a
separate architecture decision and is outside this evaluation.

## Remaining rehearsal cases

- With Docker stopped, prompt for restart and retry a verified export.
  If the engine cannot be recovered, offer a verified dated external
  backup from `LEVERAGE_BACKUP_DIR`, show its age and obtain confirmation
  of the resulting recovery point. If neither source is available, keep
  the volume intact and defer cutover until its runtime can be restored.
- Exercise failure after an earlier migration has committed. Run target
  replay, compare time zone, locale and collation, reproduce restore
  repairs and verify the API and sweep connect with restricted grants
  (including an actual denied event DELETE). Fail closed if the
  restricted password is absent. Reserve owner privileges for migration
  and backup. Reopen writes only after validating the staged endpoint.
- Verify startup health ordering, restart unless stopped, bounded
  per-service logs (three 10 MB files), secrets and loopback bindings.
  Exercise disk pressure and sleep/wake with permit, offline-lease and
  TLS clock checks. Recover the database after forced stop and boot
  replacement and verify a restored external backup.
- Run filtered static and Node arm64 builds in a separate, quota-limited
  on-demand guest. Verify build steps cannot reach workspace storage,
  grants or release permits. Terminate the worker and validate the
  host-held layout and approved digest. Give only the trusted pusher a
  scoped grant, private temporary authentication directory (0700) and
  stdin credentials. Check logout, cleanup and logs after success and
  failure. Prove explicit pre-approval and wrong-digest refusals, then
  independently read the pushed manifest and exercise the live target.
