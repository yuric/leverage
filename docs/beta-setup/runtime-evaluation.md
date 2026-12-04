# Docker-free runtime measurements

These December 2–3, 2026 component tests compare ways to run the workspace and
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
  signed supervisor. Apple's `container` CLI 1.7.1 and Containerization
  0.58.0 manifests declare macOS 15; their READMEs specify macOS 26
  for supported use. Neither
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
- The original bare Lima VM proved startup. No release image was imported
  into it and no public workspace was launched.

### Direct Apple Virtualization launch observation, December 3, 2026

A one-off developer probe booted a clone of the #177 guest disk with two
saved synthetic tasks. Lima prepared the disk. The standalone Swift
Virtualization.framework launcher is unavailable in this checkout, so
this observation cannot be reproduced from the repository. The launcher
was ad-hoc signed with the virtualization entitlement, targeted macOS
14.0, and ran on macOS 26.5.1 (25F80). The guest had no network
interface or host mounts. The launch ran without a Lima or Docker command.

The host received an authenticated HTTP 200 and the original synthetic
task ID over a virtio socket. The guest reported all four workspace
services active, the restricted database role for API and sweep, and
17 events passing replay and audit. The full launcher lifecycle took
157.21 s from process start through boot, checks and exit. Per-stage
timings were not captured. The earlier 8.29–14.73 s measures cold SSH
readiness from a bare Lima guest. Public first launch from sign-in to
interactive board remains unmeasured. The probe used development sign-in
and an existing guest disk. Notarized launch, macOS 14 hardware, hosted
signup and public-app guest provisioning and updates remain untested.

### Synthetic two-task migration rehearsal, December 3, 2026

The [repeatable migration rehearsal](../../scripts/runtime-prototype/README.md#rehearse-a-synthetic-docker-cutover)
used a fresh Compose volume and a fresh Lima/VZ guest. In the initial
102.75 s run, the source replayed 16 events with one saved task. The
stock restore refused an archive marked with a future schema migration.
The original volume reopened and accepted a second task. After the final
dump and restore, the same local session could read both tasks.

The 76.65 s follow-up, including provisioning, verified the running
Compose API container and guest used the same ARM64 manifest,
`sha256:a6cd551b8c525f875039900664374eae577dd177b10536447d5a823ab2a0472a`.
The guest database list matched its baseline after the refusal. The
final source and restored target contained one workspace, one owner,
one project, two Ideas tasks and 17 events. Criteria, reviews and
comments each had zero rows. The historical event fingerprint omitted
`xact_id`, which restore resets. Session, sweep and backup rows were
outside the count comparison.

Only PostgreSQL and the API served the restored workspace. The target
generated fresh database passwords and a new `SECRET_KEY_BASE`. The
source environment and hosting keys were never imported. The serving API
used `leverage_api`, lacked permission to delete events and accepted a
third task. A separate run of the corrected script at `e4ad143f`
repeated the one-, two- and three-task checks and audited all 18 events.
Target sweep and scheduled backup, data sealed or signed with source
keys, hosted binding, release permits and offline unlock remain untested.
Upgrading a populated installed beta, a mid-restore failure, an older
schema, fencing an installed app and reverse restore after a target
write also remain open.

A later fresh guest could no longer install nftables
`1.0.9-1ubuntu0.1` from Ubuntu's signed Noble package indexes. The
rehearsal pin moved to `1.0.9-1ubuntu0.2` in `bf2b8584`. Both modes
passed independently at that code revision. The default mode retained both
tasks through a forced stop and audited 17 events. The migration target
accepted the third task and audited 18 events with the source stopped.

## Forced restart follow-up

In a fresh disposable instance in the original isolated Lima home, the
same pinned image booted with `limactl start --plain`, `vmType: vz`,
2 vCPU, 2 GiB RAM and an 8 GiB sparse disk. The probe wrote a marker under
`/var/tmp`, ran `sync`, then ran `limactl stop --force`. Restart reached SSH
in 8.06 s, reported a new guest boot ID and returned the marker. The
original 70 s failure remains unexplained. Its host log showed VZ running
and the SSH forwarder receiving connection refusals. Collect serial boot,
guest network and SSH evidence if this fault recurs. The marker tested
already-flushed file data. The separate workspace rehearsal checked
acknowledged tasks after a forced stop on its own guest.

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
At the end of the probe the guest reported 319 MiB of used RAM after the
build and push; the host showed 769,812 KiB allocated for the guest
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

### Authenticated local approval and registry, December 3, 2026

A one-off probe used the guest's BuildKit 0.35.1 worker and Crane 0.22.1
with a Docker-hosted local registry. Its harness is unavailable in this
checkout. The registry refused a credential-free push with HTTP 401. The
local registry password could push both retained Linux ARM64 OCI
artifacts, and the registry returned both distinct manifest digests.

The workspace queued zero deployment requests before approval, refused
an approval showing the alternate digest and queued one request after
approval of the retained digest. Only then did the probe ask the hosting
controller for a grant (201). It never requested a grant before approval.
The controller used local adapters and refused the absent artifact (409
`image_not_found`), the other account (404) and deployment of the
uploaded alternate digest (409 `digest_mismatch`). It queued the approved
digest (202) and returned the same deployment on replay (200). All 23
assertions passed. The local registry credential had no repository or
expiry restriction. ECR, production scoped credentials, a pre-approval
push under that protocol and an actual app deployment remain untested.

## Next measurements

Measure the exact beta on the same idle comparison hardware. If the
forced-stop SSH failure recurs, save host and guest boot, network and
SSH evidence before retrying. The separate workspace rehearsal already
retained acknowledged writes after a forced stop. Measure fresh and warm launch to the
interactive board, peak and steady memory/CPU, download, installed
size and disk growth with all host and guest processes included.

Prototype the shared builder and trusted pusher before comparing signed
workspace candidates. Stop the guest workspace work if VM recovery
cannot preserve acknowledged commits. Record a host budget overrun for
owner review.
Stop either path on a boundary leak, failed scoped push, unsafe cutover,
or unsupported minimum Mac. These component probes have no comparable full-run budgets.
[Decision and acceptance gates](../adr/0032-evaluate-an-app-managed-linux-runtime.md)

## Remaining rehearsal cases

- Export a populated beta while writes are frozen. Record and protect
  the source `.env`, `SECRET_KEY_BASE`, database owner and restricted role
  credentials, `LEVERAGE_HOSTING_KEYS`, `API_PORT`, and backup destination,
  cadence and retention. Keep host-side support and Keychain references,
  export/backup folders, approval artifacts and the source volume
  recoverable. Keep the signing key and receipt key set unchanged,
  use the verified target build's hosted-mode and build-ID markers,
  and issue its release permit. Generate the restricted credential
  and apply `db:grants` in staging if the beta has no
  `LEVERAGE_API_DB_PASSWORD`. Rehearse that supported legacy case
  and fail closed when the candidate cannot establish least privilege.
- Rehearse the cutover and reverse restore in the ADR. Compare locale,
  time zone and collation. Verify separately dated/source-labeled backup
  histories and independent pruning. Confirm source and target replay,
  hosted account binding, scoped device-session cleanup and restore
  repairs. Test a failed migration after an earlier commit. Preserve
  both copies if reverse compatibility or replay fails.
- With Docker stopped, prompt for restart and retry a verified export.
  When the engine was removed or cannot be recovered, show a verified
  external backup's date and ask the owner to confirm that recovery
  point for read-only staging. Keep writes disabled until the source can be
  fenced, including after Docker restarts or a retired app relaunches.
  Inject interruption and disk exhaustion at each checkpoint in the ADR.
- Verify API and database bindings from the host, a Dockerfile `RUN`
  step and a second guest. Test the host gateway and every configured
  alias, including `host.lima.internal` where present, plus workspace and
  builder addresses on any shared subnet. Verify the owner API still
  works on the Mac's loopback endpoint and cannot be reached from
  another machine on the LAN. Deny builder and peer access
  to both API and PostgreSQL ports. The native database requires a
  private socket directory and authenticated owner/restricted roles.
  Test passwordless owner refusal and an actual event DELETE refusal
  as the restricted API role.
- Verify startup ordering, startup after reboot, bounded per-service
  logs and the behavior agreed for app quit. Exercise disk pressure,
  sleep/wake, TLS clocks, offline expiry, forced stop and boot
  replacement. Verify sweep, daily backups and an external restore.
- Build static and Node arm64 images in a quota-limited disposable
  builder without cached images. Prove approval refusal, worker
  isolation, durable host artifact, trusted pusher cleanup and
  credential secrecy. Verify both the registry's matching manifest
  and rejection of a different digest under the real scoped grant.
  Exercise the deployed app on the disposable target.

## Docker call-site inventory

The shipped app currently quits by checkpointing its lease and stopping
the helper and its managed agents. Normal quit leaves the Compose API,
PostgreSQL, sweep and backup running. The release block uses a distinct
pause path. The owner decides whether the candidate must preserve
background service operation after quit.

| Callers today | Docker-free path and verification required |
| --- | --- |
| Mac startup and release checks: `Live`, `DockerLocator`, `StartupView`, `ServerSupervisor`, `ServerFiles` | Replace Docker discovery and launch, engine health, image inspect/load, volume inspection, Compose start/stop, upgrade backup/schema preflight and release pause. Exercise fresh GUI startup, missing images, upgrade, interrupted service, release block, quit and relaunch. |
| Helper: `HostedApps` and `DockerTool` | Replace engine/store check, Buildx, image tags, context resolution, registry login/push/logout and digest checking. Run both approved live-app cases and the negative grant/digest cases on a Docker-free Mac. |
| Bundled MCP: `LEVERAGE_MCP_COMMAND` | The product passes the absolute host `LeverageMCP` executable path into the API; it contains no Docker command. Pass it through replacement configuration and verify the join instructions launch that executable and reach loopback. |
| Owner/operator runbook: [Deployment](../DEPLOY.md) | Replace Compose status/logs and stop, manual backup, staged restore, catalog maintenance and replay/diagnostics with supported runtime controls. Exercise each replacement on the disposable release. |
| Release/rehearsal scripts: `build_app.sh`, `check_release_bundle_access.sh`, `caio_release_check.py`, and the Mac release wrappers | Build work may still use Docker on CI. Rehearse the signed artifact with a Docker-free Mac and update its support checks for the new bundle, sole workspace and cleanup. |
| Development/CI scripts: `e2e_*`, `smoke_app.sh`, `restore_drill.sh`, `speed_run.sh`, `eval_rule.sh`, `real_*`, `made_up_provider_check.py`, `check_*`/`test_*` fixtures, the builder README’s API image build, `builder/approval/rehearse.sh` and the optional offline-preparation tools container | Retain developer Compose when useful and label it development-only. Audit direct and indirect Docker calls in `mac/`, `scripts/` and the deployment runbook at prototype review. Exercise release-entry smoke, restore, MCP and diagnostics with Docker absent, without treating fixture commands as owner prerequisites. |

## Separate signed static-site builder (December 3, 2026)

A private Developer ID Mac process used Virtualization.framework to boot
a separate Ubuntu ARM64 guest with BuildKit 0.35.1. The Mac launched the
process with system utilities on its PATH. The guest had loopback only
and no host mount, Docker engine or registry credentials. Its signed
read-only media carried the definitions emitted by the Swift AppManifest
for a synthetic static site. The guest stopped its build daemon before it
returned the OCI archive over virtio and powered off.

On the first run the Mac verifier rejected the artifact. The fixture
snapshot now travels as a POSIX archive so its filenames survive the
read-only media. On a fresh corrected run the guest verified exactly
three input filenames, including the excluded file and its synthetic
marker. The Mac checked one ARM64 manifest and its config and layer
digests, the two allowed output files, and every uncompressed layer byte
for the forbidden marker. The archive passed. The 167.63 s cold process
included base expansion, boot, build, transfer and shutdown. Base
expansion finished at 3 s, the guest began the build stage at 162 s and
exported the layout at 163 s. Its digest was
`sha256:38af3b016639dd4460242135d1c11b148eef579485dd2113367986c94ed4794d`.
The independent fresh run took 160.79 s and produced a different digest.

`systemd-networkd-wait-online.service` was waiting for a device the
builder lacks. On the same Mac, masking that unit in a private copy of
the pinned guest reduced the 160.79 s lifecycle to 49.14 s and 59.36 s
on fresh writable disks. Both resulting ARM64 artifacts passed the host
checks. Two builds with the repository's offline image preparer produced
identical compressed bytes, SHA-256
`a55c14fe15b399f6828cd0ecabee1fb0d60b9cc874a727e248723d21a4524ed2`.
A fresh run of the signed app built from e2bd4dd0 took 44.80 s. It
verified the snapshot at 12 s and exported at 14 s. The Mac verified
`sha256:9ecc890b13d588890ded6eecacd254c464a772b6302dfc03e30ad229016fbaf2`.
The earlier repository approval fixture then passed all 23 assertions and the
workspace log replay for that exact archive. A separate session ran the
same signed package against a fresh disk in 47.89 s and passed all 23
assertions for
`sha256:c5637de0bed3b0848e186c3b8fd577a7f18b137f703c232b2c0ff1d0ac8cfefa`.

Both retained apps passed a later strict Developer ID signature check
for the release team `G5Y92AUZTW`. Their measured identities are below.
The original run logs do not record per-launch package hashes.
The corrected unmasked and offline-masked pairs used the respective
package paths; the independent masked wrapper also verified its signature
before launch.

| Retained builder | Unmasked | Masked |
| --- | --- | --- |
| CDHash | `1477db0299c3aa585c4c951d2d8cde56b7fa66bf` | `13fac272cf428172efd94a4c0efa92ce2a3b60a6` |
| NativeBuilder SHA-256 | `48de2fcb229b0d6b7d99f37384183bf398ee3561c337456c49e41475e860eb1f` | `e86cad779d113c63e23172512062e36d88dd8ddf599b7bf5248f390eac04ff70` |
| Compressed base SHA-256 | `6a71ab295ddfa873cc432d430182387b105b2043b33c32d37344c92e3b630263` | `a55c14fe15b399f6828cd0ecabee1fb0d60b9cc874a727e248723d21a4524ed2` |
| Builder ISO SHA-256 | `3a5a00c8f31b876bcc8712e24b109662d95837ec8e6aef514c40b7a99db32708` | `10c5cea41868fe4bb0621c0f64b5ed34aec7e58de075bd6d778e02d70d172332` |

The 167.63 s, 160.79 s and 47.89 s runs used independent private
approval wrappers outside the checkout. The 44.80 s run used the
repository approval fixture. Both retained masked artifacts (44.80 s and 47.89 s) subsequently
passed the revised repository fixture at 998958c2 with 25 assertions
and event-log replay apiece. The signed packaging inputs, guest scripts,
Swift AppManifest, LeverageKit, API and hosting sources are identical
between e2bd4dd0 and 998958c2. The changes in those input paths
were confined to builder documentation, host verification, staging and
the approval fixture. The measured 44.80 s
includes 30 s after the guest reported export and began shutdown. The
private guest journal does not establish how that time was divided.
Each cold run expanded approximately 3.5 GiB into its own writable disk.

With the host and fixture checks revised after independent review, the
Mac verified each retained archive, rejected the wrong layout before an
upload, uploaded after the fixture observed the workspace approval and confirmed
the registry digest. The loopback registry required credentials for a new
upload (HTTP 401). The workspace refused a helper start before approval.
The hosting controller refused the absent image, an uploaded alternate and
another account. The approved digest queued and replay returned the
same deploy. The trace supplies a synthetic snapshot hash. Binding the
real helper snapshot to the build remains open. Issuance of a hosting grant before approval remains untested. The
pre-existing, local registry-wide basic credential can push other digests. The pusher checks locally and
hosting independently checks the deploy digest.

A separate five-minute signed local grant test used an issuer and
registry configuration outside the checkout. Anonymous and
other-repository uploads returned 401, the scoped write returned 201
and GET returned the exact approved manifest bytes. Production grant
issuance remains untested.

This was a development Mac with Docker installed. It hosted the
disposable control-plane fixtures separately. The signed direct-VZ build
was static-site only and independent of the shipping helper. The observed
durations include first-boot provisioning. [Build and verification
procedure](../../scripts/runtime-prototype/builder/README.md).
