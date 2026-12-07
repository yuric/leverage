# Docker-free runtime measurements

These December 2026 measurements compare ways to run the workspace and build
a live app on Apple Silicon without asking the owner to install Docker.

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
  steady idle measurements. That development run did not time a clean
  download or hosted sign-in.

## Signed beta.7 and managed candidate, December 4, 2026

Stock beta.7 (build 295, source `3a970979`, ID
`03fa8a16-50ce-4279-bd89-059f417766e6`) had a stapled notarization
ticket. Its DMG SHA-256 was
`81b5c9aebbec3f98c6a555676b93531a9aac6fc396fac401da3faa041c1ef288`.
The private candidate (ID `b77323b3-2533-4857-92dd-9f6cdab232c7`)
was Developer ID signed by the same team. It was packaged without
notarization. Its DMG SHA-256 was
`1920ed467684be907d979bf13d4e5e4ae9563a0acdbd13670fe7923addb7843e`.
[Candidate source](https://github.com/yuric/leverage/commit/13756e54603c3ea6d81fdd2c3628652a5b36d125)

On a 96 GiB M3 Ultra (Mac15,14), macOS 26.5.1 (25F80), LaunchServices
opened the candidate first (`open -n -g -a`), with a fresh support folder
and no launcher environment. Beta.7 was opened the same way with
`LEVERAGE_SUPPORT_DIR` and `LEVERAGE_COMPOSE_PROJECT` set to its own fresh
support folder and Compose project. The harness first created that
project's Docker network with subnet `10.251.190.0/28`. Docker Desktop
4.85.0 and Engine were running throughout, with the beta images present.
Neither engine start nor image loading was timed. Both builds used the
same verified hosted account and ended with sign-out and Quit. These were
LaunchServices opens, not a Finder open of a quarantined download.
Quarantine, Gatekeeper and page-cache states were unrecorded, and the
Mac was not restarted. The candidate was not notarized, so a quarantined
copy could be assessed differently by Gatekeeper. That case was not
measured. The candidate's cold time includes first-run base expansion on
its fresh support folder, which was not timed separately. The beta's
cold time excludes Desktop start and image loading. Host load was shared
throughout.

| Measurement | Stock beta.7 | Private candidate |
| --- | ---: | ---: |
| Signed app download, bytes | 171,608,551 | 996,084,131 |
| Installed app, allocated KiB | 219,804 | 1,064,596 |
| Cold open to sign-in form | 11.542 s | 41.015 s |
| Sign in click to interactive board | 3.420 s | 3.273 s |
| Cold open to interactive board, including form entry | 16.965 s | 46.448 s |
| Warm open after ordinary Quit to interactive board | 4.957 s | 13.350 s |

The managed candidate exceeded the cold launch-to-board budget by
29.483 s and the warm reopen budget by 8.393 s. Its Sign in click to
board was 0.147 s faster. Each timing is one observation per build.
Cold open included 2.003 s
(beta) and 2.160 s (candidate) between observing the form and pressing
Sign in. The observer waited for Task board and Add task, choosing Set up
later when offered. Its appearance per run was unrecorded. A separate
launch of the same candidate build (`b77323b3`, normal launch with a
disposable login) took **76.915 s to the form** and 13.332 s to the warm
board; its receipt records a reopened task. Whether that run also had a
fresh support folder is unrecorded. Its cold board time was unmeasured.
The beta was not rerun. After
Quit the beta's four services stay up. The candidate stops and reboots
its workspace VM. Quit-to-exit time was unmeasured for both.

A new beta user also needs Docker Desktop. The vendor returned a range
response identifying the 4.85.0 arm64 DMG as 573,592,444 bytes, bringing
the two downloads to 745,200,995 bytes before image transfers. No clean
transfer was timed. Installed Desktop added 2,202,852 KiB excluding
`Docker.raw`, for 2,422,656 KiB in the two app bundles. The candidate
download was 250,883,136 bytes larger than both beta downloads combined.
Its app used 1,358,060 KiB less than both installed bundles. Counting
the candidate's closed support folder, its app and data used 3,128,452
KiB. The beta's share, taking its app, support folder, PostgreSQL data
and both images at twice their logical size (an assumed upper bound, not
measured), is at most about 908,980 KiB. For a user who already has
Desktop, the candidate therefore adds roughly 2.1 GiB or more of disk.
[Docker Desktop build 235549](https://desktop.docker.com/mac/main/arm64/235549/Docker.dmg)

After an eight-second settle, 46 samples over 30 seconds on each board
gave the following medians. The Mac measured process trees with `ps`
and identified each VM by its open disk. One logical core is 100% CPU.

| Processes | Resident memory or working set | CPU |
| --- | ---: | ---: |
| Beta app and descendants | 164.5 MiB RSS | 15.15% |
| Four beta containers, nine Docker samples | 516.0 MiB working set | 4.57% |
| Whole shared Docker VM during the beta run | 40.35 GiB RSS | 135.35% |
| Docker Desktop host processes and privileged helper | 1.45 GiB RSS | 10.30% |
| Candidate app and descendants | 192.5 MiB RSS | 13.50% |
| Dedicated workspace VM | 2.581 GiB RSS | 11.15% |
| Candidate app and VM, combined per sample | 2,835.0 MiB RSS | 25.50% |

The Docker VM served 39–42 other containers. Its RSS includes the beta
containers. Shared pages can appear in multiple processes' RSS.
Exclusive beta idle and peak costs remain unknown. The cold-phase
maxima (launch to board) were 2,815.9 MiB RSS and 181.5% CPU for the
candidate's app plus workspace VM, and 162.1 MiB RSS and 30.7% CPU for
the beta app alone. These are phase maxima, not session peaks. The board
hold's maximum for the candidate was 2,837.1 MiB and 93.1%, and the beta
app's was 164.6 MiB. The candidate's highest summed app-plus-workspace-VM
sample in any phase was 2,840.6 MiB, during the web-app build. The only
memory data are summed RSS on this 96 GiB Mac. Memory pressure,
compression and swap were unmeasured.

The candidate's new 8 GiB sparse disk allocated 1.891 GiB by the form,
1.957 GiB at the board and 1.967 GiB after warm reopen and
Quit. The closed support folder used 2,063,856 KiB (3,128,452 KiB with
the app). The beta used 1,120 KiB in its host support folder and 70,432
KiB in the PostgreSQL directory inside the VM at the board. Its images
also occupy shared layers in `Docker.raw`, which grew from 111.115 to
111.188 GiB across all jobs during the beta run. The beta's exclusive
first-run allocation and long-term growth for both builds are unknown.
Both workspaces wrote their daily backup.

The signed workspace and builder used 569.52 and 390.10 MiB allocated
inside the candidate. The VM launch code at the candidate's source
(`scripts/runtime-prototype/signed/main.swift` and
`builder/worker/main.swift`) sets two vCPUs and 2 GiB of assigned RAM.
The dedicated workspace VM process nonetheless had a median 2.581 GiB
RSS, above that assignment. The receipts do not explain the difference,
so it is unattributed (host virtualization overhead, shared pages or
something else). The GUI and both virtualized launchers target macOS
14.0, crane 12.0, per the comparison receipt. The child apps package
separate compressed bases (SHA-256 prefixes `a55c14fe` and `a925dfb3`
respectively). Their CDHashes were
`2f4342fe6b682fa4d0fab3339a9fbb28587f5cfb` and
`beca6a2d895ca5b72ff8ff63b1983184b8f0783b`.

Image provenance is only partly established. The candidate's package
build log records its API arm64 manifest as `7c2c5bfa`. That build passes
a per-build `LEVERAGE_RELEASE_BUILD` argument and was made from the
candidate source, not from beta.7's. The manifest `55c89630`, which an
earlier draft cited for beta.7, appears in no retained receipt, so it is
unverified and not relied on. Whether the two API images differ in code
or only in build provenance was not checked. The beta's Compose file pins
the PostgreSQL index `97fb5337`. The candidate's package script pins the
manifest `e6bb6bb7`. No receipt shows whether `e6bb6bb7` is the arm64
child of `97fb5337`; that relationship is unverified.

With the board open, the harness started the builder worker with an
environment of only `PATH=/usr/bin:/bin`. That describes the worker
process the harness launched, not the guest's environment. The builder's
README and its VM configuration code set no network device for the
guest, but this run did not inspect the running guest. From launching the
worker through exit and local OCI verification took 54.07 s. The
`web_app` fixture runs `node /leverage/events.mjs` with the Lambda Web
Adapter. Its manifest
`sha256:e42a1ddfe6bbeded40912ce559811d212c2ee1ad4c24cd977f586f25edecdfc0`
references ten layers. Across 81 simultaneous samples the app, worker and
both VMs peaked at 4.608 GiB RSS (4,831,472 KiB). At that sample the
worker VM was 1,884,448 KiB (1,840.3 MiB), the workspace VM 2,710,688
KiB and host processes 236,336 KiB. The worker VM's own maximum was not
separately recorded. The retained export directory for that digest
measured 79,676 KiB allocated by `du -sk` (81,549,601 bytes of files)
when checked afterward. Peak temporary disk and the beta's
build peak were unmeasured.

The private measurement archive identifies the timing and resource
summary as `comparison.json`, SHA-256
`85ce31108c3b0568d4cc9f6e84f18ce60ab80c3a07dfc9b9ee573bcf51c26d8c`.
It includes the per-build timings and samples, the concurrent worker
sample and the timing harness (`measure.py`, SHA-256 prefix `7b7a438a`,
and `measure-ui.swift`, `83d1742a`).

## Signed native workspace with hosted sign-in

On the same 96 GiB M3 Ultra, the final signed native build
`2fb31ca7-bc75-4a38-9924-1a5d3cac0f7c` opened from an installed copy
of its DMG, SHA-256
`986bed80661ad128259dd9758c577acab76124eba4b959d6725954b53d66a13e`.
The package contains the native workspace and the separate Linux image
builder. The installer was 481,780,129 bytes. The installed app used
664,304 KiB and its closed support folder used 70,584 KiB after the task
and backup. These allocations describe one fresh workspace.

| Native endpoint | Elapsed |
| --- | ---: |
| Open through LaunchServices to the hosted sign-in form | 9.980 s |
| Begin entering credentials in the visible form to interactive Task board and Add task | 5.256 s |
| Warm reopen to interactive board with the previously created task visible | 6.678 s |

The sign-in timer started before form entry. The beta's 3.420 s timer
started when the observer pressed Sign in. The native cold launch and
form entry were separate observations with an untimed gap, so cold open
to board is at least 15.236 s (9.980 s plus 5.256 s) plus that gap. The
native warm endpoint waited for the saved task and included a PostgreSQL
restart, while the beta's services stayed up after Quit, so the 6.678 s
and 4.957 s warm figures are not matched endpoints. On the preceding
signed native build `f07fdd37`, the same observers measured 13.235 s to
the form and 5.680 s from starting form entry to the board.

The build is Developer ID signed (team G5Y92AUZTW, hardened runtime) and
was not notarized. The hosted account authenticated. The test created a
task in the app and it appeared again after normal Quit and reopen. That
task was created, not completed, so the release gate of completing a
stand-in task on this build is still open. Quit closed PostgreSQL, and
the scheduled backup wrote a 925,401-byte dump with mode 0600. The
lifecycle receipt records the signed helper running, 19 child
processes under the app, and `no_docker_socket_or_vm_disk_open` true, meaning no
Docker socket or VM disk was open under the app. Docker remained
installed on the test Mac. Provisioning a live app was not exercised with
this native build, and no concurrent image build was run, so the native
option has no live-app rehearsal of its own. The receipts do not contain
a macOS 14 run, a deployment-target check of the installed binaries or a
library-closure check; the qualification receipt only states a macOS 14.0
target. There were no idle or peak CPU or memory samples of this signed
board. The separate development-services probe is not this build and is
not an idle figure for the signed board. It sampled 12 processes 57 times,
with a median of 475,008 KiB RSS and 0.0% CPU. The signed run had 19
child processes, and the retained receipts give no build ID for the
probe.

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

On December 3, `xcrun vtool -show-build` reported an `LC_BUILD_VERSION`
minimum macOS of 26.0 for both locally installed executables, PostgreSQL
17.10 and Ruby 4.0.9. The public app targets macOS 14. `otool -L`
reported absolute Homebrew paths for PostgreSQL and dependencies including
gettext, zstd, lz4, OpenSSL, krb5 and ICU. Ruby also linked its Homebrew
library by absolute path. These Homebrew binaries cannot be copied into the supported app.
The [signed native workspace](#signed-native-workspace-with-hosted-sign-in)
packages its own Ruby 4.0.10 and PostgreSQL 17.12 and verified 135 signed
Ruby and gem binaries. A relocatable build targeting the supported
minimum, with its gems and library closure, remains an open requirement.
No retained receipt shows a deployment-target or `otool -L` result for
that build or a run on macOS 14.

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

### Stand-in task completed in a fresh guest, December 3, 2026

The [completed-task rehearsal](../../scripts/runtime-prototype/README.md#rehearse-a-completed-task-across-two-guest-restarts)
used the API and Swift client from `4372c439` on macOS 26.5.1 (25F80).
The API image was prepared using Docker before the run. Its guest manifest
was `sha256:d14c8877bc94d4694622aa3c2912613f76b9447346c17daeb8bd7a1b6cde4bd6`.
The first runtime command excluded Docker tools from PATH on an M3 Ultra
with Swift 6.3.3 and Docker Desktop installed and running. The guest checked for absent Docker tools and
socket, then served the workspace through containerd and runc.

The first run of the unmodified Swift core-loop test passed in 24.465 s. The real helper
started a builder and reviewer using stand-in tools. Their task reached
Done after one failed and one passing review. Before shutdown, after a
graceful guest restart and after a forced stop and restart, the original
owner session read the same Done task on the board and task page. Its
task record, two build criteria and one independent review criterion, two
reviews and 30 task events had identical
hashes on all three reads. All 60 workspace events passed independent
replay and audit before shutdown and after the forced restart. Each boot
recorded a new sweep, and PostgreSQL showed the restricted role for the
API and sweep. This exercised the board API under development sign-in.
The public app launch, hosted sign-in and clean hardware gates remain open.

An independently provisioned guest repeated the first sequence in
16.632 s with the same counts. A third run forced the guest off before
any graceful shutdown. The real Swift core loop passed in 18.985 s. The
same owner read the same task on all three boots, with 30 task events,
two reviews and three criteria. The workspace replay and audit matched
on all three boots at 60 events. The imported API manifest was
`sha256:7b8851cb0c0c5cca9634228320b147f33d235b2592b7cce514adec15487489c7`,
built from the API tree of `e99eff47`, identical at `aca03795`. The
launcher detected a host Docker socket. It excluded the Docker tools
from its command path. On a clean checkout of `3bcf6c00`, the isolated
Apple Swift 6.3.3 core loop passed in 16.402 s. The host Docker socket
was present. The script imported the same API manifest
`sha256:7b8851cb0c0c5cca9634228320b147f33d235b2592b7cce514adec15487489c7`
built from `e99eff47`. Its API tree matches `3bcf6c00`. On the forced
boot PostgreSQL
reported automatic recovery. All three boots matched the 60-event audit
and task receipt SHA-256
`196654bbbedab255b9c923dce0f27e2951afa237854d864f3b47033ca134ae27`.
The launcher retains the source commit and working-tree status and sets
the Mac home and temporary directory for Swift inside the rehearsal.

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

## On-demand signed image worker (December 4, 2026)

The [on-demand worker](../../scripts/runtime-prototype/builder/worker/README.md#december-4-2026-measurements)
returned verified Linux ARM64 images for static and dependency-free web
snapshots supplied after signing. On the 96 GiB M3 Ultra the cold web run
took 49.97 s through publication of the OCI result. The separate child
occupied 399,464 KiB. Its read-only shares carry the snapshot and generated
definitions. The guest exposes its bounded output as a block device. The
worker guide records the bundle identities, sealed input hashes, duplicate
refusal, cancellation and recovery observations. Clean minimum-spec
hardware and the Docker-free public release check remain open.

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
same deploy. The preliminary malformed-layout and unchanged-index substitution checks
used private stand-ins outside the checkout. The trace supplies a
synthetic snapshot hash. Binding the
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

## Production static-site push, December 4, 2026

A fresh run of the private Developer ID builder produced a Linux ARM64
OCI archive. The Mac verified the signed application, the archive graph,
the two expected site files and the exclusion of the fixture marker.
The builder ran with the system-only PATH and exited before the push.
Both retained builders passed strict Developer ID verification against the
same team as beta.6. The static-site builder's CodeDirectory hash was
`c69a2cd6c858f222389bf04bbb60a3f6632ba116`. The approval workspace used
beta.6 build `4043797e-f0a1-49aa-8996-4e72a3229076` on macOS 26.5.1
(25F80).

The signed builder used its bundled fixture. The beta.6 approval workspace
ran under developer Docker with a real disposable hosted account and the
service's published receipt keys. Stand-ins prepared the task and review.
A script posted the digest to the helper API. Before owner approval the
workspace had zero deploy requests. A script using the authenticated
owner API submitted a different shown digest and received a refusal.
Submitting the displayed digest queued one workspace deploy request.

A separate Mac script read the approved request's workspace, task,
action and digest, supplied the fixture's static-site manifest and
requested a push grant from production hosting using the account's
hosting token. The service returned HTTP 201 and credentials described
by the hosting protocol as repository-scoped. The script checked the
assigned repository and digest, then used a pinned crane client over TLS
to push the retained OCI image. Both the digest fetched by tag and the
SHA-256 of the manifest fetched by digest matched the approved value:

```text
sha256:7304e93715ba5a93fc70342597e33f0b6c15fb2b8a7faea5263bcfb71cb28ce8
```

The task's hosting record was subsequently read back as `reserved`, with
no live image digest or deployment time. No deploy was requested. Its
repository retains the rehearsal image for receipt verification. The
Mac removed the temporary registry credentials and the isolated approval
workspace, signed out the local owner and revoked the native sessions.
The service documents a 15-minute hosting token and push grant.

On December 4 the Mac wrote the successful reverse-restore receipt at
16:51:33 UTC. The launcher opened its log immediately before invoking
the static builder at 16:53:12 UTC. The Mac wrote the build digest at
16:53:57 UTC and the
verified production push receipt at 17:04:25 UTC. The migration and
replay evidence are recorded in [the migration PR](https://github.com/yuric/leverage/pull/316).
The scripted workspace refusal covered a digest mismatch before approval.
The run established no independent approval check at the hosting boundary.
Production grant refusal before approval, cross-repository denial, a
different digest at deployment, the shipping helper and the public Mac
without Docker remain unverified.

## A task’s own files in the private helper, December 4, 2026

On the 96 GB development Mac, the release-compiled helper had the same
Developer ID team as beta.6. A private compile flag selected its image
backend. The helper polled the disposable workspace and took the
`snapshot_work` and `build_image` requests. The workspace services came
from beta.6 and ran in developer Docker. Two stand-in seats submitted
and reviewed a static site made for this task.

A separate verifier recomputed the frozen snapshot’s hash. The signed
beta.6 review responses returned the task folder as the top-level work
reference. For this run the reviewer compared the files at that path
with the frozen copy before passing the review. The helper built from
the frozen copy. Its worker ran in a two-CPU, 2 GiB Linux guest without
host mounts. The BuildKit daemon ran under a systemd IP deny filter. The static
definition contained no RUN step to exercise egress from build containers.
The helper supplied the generated Dockerfile, requested Linux ARM64 and
retained the manifest under its SHA-256 digest:

```text
sha256:447702107592225471a3ae7da416647396f97311d553aeb879af4c2cc8dd9713
```

The verifier hashed the manifest, config and layer and compared all three
files in the image with the task’s files: the page, its nested SVG and
the app manifest. The environment marker stayed out of the snapshot.
A second dotfile reached the snapshot and stayed out of the image.
The owner’s pending approval showed the helper’s digest. At that point
the server had completed two helper requests and queued no deploy.

After owner approval, production hosting granted access to the disposable
task’s ECR repository. The helper pushed the image. An initial observer
check tried to read a layer with the push credential and stopped the
request before deployment. The operator corrected the check to fetch the
manifest, which that grant permits. The ordinary Retry deploy reused the
approval and obtained a fresh grant. The registry’s 476 manifest bytes
matched the verified local manifest byte for byte.

Hosting deployed that digest and returned a signed receipt. The workspace
accepted it and marked the task Done. An independent OpenSSL check
verified the signature with the published receipt key and matched the
workspace, task, action, digest and address. The site remained private.
After a normal web sign-in, the owner opened it through its gate and
verified all three served files against the originals. The earlier
push-only reservation was still present when the new task went live. At
the owner’s request it was subsequently removed through the hosting API.
The new site continued to serve the same three files.

Both attempts used the same release build from the source subsequently
committed at `a6d289264977a1f6d8287bce66b62e59091c775b`. The source was
in the working tree at signing. The build command, worker configuration
and upstream archives are in the [builder guide](../../scripts/runtime-prototype/builder/README.md#build-a-task-snapshot-with-the-helper).
The helper and its rehearsal-named copy had identical signed bytes.
The verified Developer ID team was `G5Y92AUZTW` and the CDHash was
`f8ad03ba07e2ceb42a7db59adc398fcdd51a9556`.

| Staged executable | SHA-256 on both attempts |
| --- | --- |
| LeverageHelper and LeverageHelperJourney | `db764aa5e121297ac9bbe59bbc3a2398dedcaa26defd02bd2ea5dfa425b746e8` |
| buildctl | `78c984385e3f3497f94226ba43b976abbb90dbff3dd4624ea3a66b9e42e11975` |
| crane | `712be73700414edb792c9d7dd07315ff6ef1200decd6b2363e4ab834babb302d` |

The diagnostic observer listened on loopback between the helper and the
production hosting control API. It forwarded the owner's approved
workspace, task, action and digest with the helper's authorization. It
held the returned registry credential in memory for the independent
read before forwarding the deploy request. Its evidence files retained
the tuple check, digest, sizes and outcome. They contained no passwords
or bearer tokens. Both grants have expired and the observer has exited.
The operator corrected only the observer between attempts. The helper
called the upstream crane executable directly both times. Its code-signing
identifier was `com.leverage.rehearsal.helper` with the hardened runtime
and timestamp. The private launch specified a loopback workspace API,
the observer's loopback hosting URL and a separate support directory.
The disposable owner registered the helper through the workspace API.
Its hosted session was delivered through the helper's stdin. The final
observer source SHA-256 was
`1a3215433655e6509671d85e0717e4e4c1cf72aae8ada60c1f640d70747550c4`.

A separate local API rehearsal exercised the frozen review reference on
the corrected server. A real Claude reviewer read a synthetic single-page
app at the path from claim and refresh. It identified the unique page
title and correctly failed the criterion because entries disappeared
on reload. The workspace recorded that verdict through the normal API.
This check used a trace-seeded task with a read-only snapshot fixture.
The helper suite separately checked that its snapshots refuse writes
and new files. The production hosting rehearsal used stand-in seats.

The review claim and briefing refresh now return the same work reference
as the briefing itself. HTTP tests cover the frozen snapshot, a waived
snapshot and an ordinary task. The beta.6 workspace used in the live run
predates that correction.

The public beta still uses Docker. Public qualification covers the packaged worker and pusher, static and
web tasks through the public helper, retained-image recovery, hosting
refusals, installed migration and recovery, background services and
matched resource measurements. It requires clean signed builds on macOS
14.x and 26.5.1 without Docker, including a physical 8 GB M1. [Private build procedure](../../scripts/runtime-prototype/builder/README.md#build-a-task-snapshot-with-the-helper).

## Private offline web-app build, December 4, 2026

A second signed private builder used the same read-only ARM64 Ubuntu
base and BuildKit version as the static-site builder. Its CodeDirectory hash
was `1691aca87eb7ad2f78ef0a8ebe0304ee3014ccd4`. Release preparation
selected the ARM64 Node and Lambda Web Adapter manifests from the pinned
public base images, checked each selected digest against the ARM64 entry in
its verified upstream index and stored the layers on the guest’s read-only media.
The guest booted with only loopback and read both bases locally. It used
the generated web-app Dockerfile and its ignore file with a dependency-free
Node fixture. The native snapshotter exceeded the seven-minute diagnostic
limit. The overlayfs run completed its checks in 49 seconds.

The guest started the exported filesystem with the image's environment,
entrypoint and command. The app responded to its HTTP health check.
The Mac received 81,562,112 bytes, checked every compressed layer and
uncompressed layer digest, inspected the app files and confirmed that the
excluded fixture file was absent. The verified manifest was:

```text
sha256:1c77fed93969b8d8ae99e8af51153cf81b3952fc476368687a72ab4efcb7931e
```

This was a private development build on the same Mac. The production
push above used the static-site image. Web-app deployment, database
migration at the hosting service, external npm dependencies and the
customer Mac package remain outside this result.

## Installed managed candidate task, December 5, 2026

An installed private signed managed candidate (build
`d325c28b-cd6c-423c-8702-0f78a90f5b6d`) took one task through Mac
approval, build and push. Docker was installed on the Mac but denied to
the app. The receipt is `combined-installed-task.json` in the December 4
signed-workspace release folder.

- The owner approved image digest `2e028abc…4b4a92` from the Mac.
- Before approval the receipt records no account token mints and no
  registry writes.
- The push grant and the deploy request both carried the approved digest.
  The registry manifest had the same digest, and the task reached Done.
- The registry was a loopback registry and hosting was a stand-in. There
  was no production deployment.
- The receipt labels the guest and worker "signed native" without further
  detail.

The run did not exercise refusal of an early push or of a different
digest.

## Live-app push refusals in automated tests, December 5, 2026

These are automated tests of `main` at `c76c2952` and the tests added
with this section, run on the maintainer's Mac without Docker. The
hosting service ran on its in-memory fakes and the AWS SDK's stubbed
clients, the helper against its stand-in hosting service and stand-in
`docker` and `crane`, and the API against a local PostgreSQL. No
registry, AWS account or hosting deployment was used, so nothing below
shows what ECR or IAM enforce.

**A push before approval.** The workspace asks the helper for no deploy
before the owner approves the digest. It refuses the helper's Start
action before approval, even one naming a deploy request the server
never queued. Approval then asks for the approved digest only
(`api/test/engine/hosted_apps_test.rb`, "before the owner's approval no
deploy is asked of the helper and its Start action is refused"). The
managed helper's snapshot and build mint no hosting token and send no
grant or upload request (`ManagedHostedImageTests`, "The private helper
deploys its recorded managed image"). The installed run above recorded
the same before approval. The hosting service returns registry
credentials only with a grant it issues. A call refused before the grant
is bound, such as an invalid token or a binding mismatch, makes none
(`hosting/test/push_grant_scope_test.rb`). A call refused later, at
`take_latest_grant!`, may already have made short-lived credentials but
does not return them. In the service templates only
the push role may upload an image, and only the control API's role may
assume it (`infra/hosted-apps/test_templates.py`, `PushRoleTest`). The
December 3 probe saw a local registry refuse a push without credentials
(HTTP 401). ECR's refusal of an upload without the grant's credentials
has not been observed.

**A different digest.** The helper's pusher refuses a grant for another
digest before `crane` runs, and fails the push when the registry reports
another digest (`ManagedImageStorageTests`). The helper stops before
Start action when a grant binds another digest than the approved one,
and reports a failed push with no receipt when hosting refuses the
deploy `digest_mismatch` (`HostedDeployTests`). Hosting refuses a deploy
of another digest even when that image is in the grant's repository
(`409 digest_mismatch`). It finds no image when the approved digest is in
another app's repository (`409 image_not_found`), and publishes the app
from `<repository>@sha256:<grant digest>` only
(`push_grant_scope_test.rb`, `control_api_test.rb`). The workspace
refuses a receipt for another digest
(`deploy_receipt_tamper_test.rb`). The digest is enforced at deployment,
not at upload: a grant's credentials are scoped to the app's repository,
not to one digest, and stay valid for up to 15 minutes
(`GRANT_SECONDS`), even after the grant is superseded or waived.

**A grant before approval.** The hosting service has no record of the
owner's approval and does not check one. A valid hosting token for the
account gets a grant for any digest. Before approval the workspace
issues no deploy request, refuses Start action and accepts a receipt
only for a started deploy's grant. A process holding the owner's hosted
session could still get a grant, push and deploy outside the helper. A hosting-side refusal needs a design
change. The owner accepted this for beta on 5 December 2026, on
condition that hosting checks the approval before general availability;
[#343](https://github.com/yuric/leverage/issues/343) tracks it.

**Another repository.** Each grant's role session is narrowed to its
app's repository. Its policy allows the upload actions on that
repository only. It does not allow them on another app's repository
under the same registry, a name sharing its prefix, or the same path in
another account or region (`push_grant_scope_test.rb`). The helper's
pusher refuses a grant whose repository is outside the grant's registry
(`ManagedImageStorageTests`). IAM's enforcement of that session policy
against a real push has not been observed.

## Next measurements

Repeat the signed beta and the managed candidate on an idle dedicated Mac to include
the beta's full Desktop overhead. Time first launch after a Mac restart
with both backends stopped, first image load, hosted sign-in to the board,
warm reopen and Quit to exit. Record all host and guest processes, peak
and steady CPU and memory, physical footprint, memory pressure, swap and
compression. Measure first-run and longer-term disk growth and builder
temporary storage. The signed native build still needs a continuously
timed cold open to board, idle and peak resource samples, and a concurrent
live-app build.

Exercise each public candidate on clean macOS 14.x and 26.5.1 with Docker
absent and build a live app with the board open. The owner waived only the
physical 8 GB M1 check, and 8 GB M1 Macs remain supported. Stop on loss of
an acknowledged write, a boundary leak, a failed scoped push, an unsafe
cutover, a failure on macOS 14.x or evidence that a path cannot support an
8 GB M1 Mac. Bring observed budget overruns to the owner.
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

## Signed hosted-workspace diagnostic, December 3, 2026

A [private Developer ID package](../../scripts/runtime-prototype/signed/README.md)
booted the pristine Ubuntu ARM64 base directly with Virtualization.framework
on macOS 26.5.1 (25F80), M3 Ultra, 96 GiB. The native executable targets
macOS 14 and carries the hardened runtime and virtualization entitlement.
Both it and the read-only disk image passed strict signature verification.
The unsigned test permit was supplied separately. The guest had no network
interface or host folder mounts. System gzip and the signed package media
were sufficient on the host at runtime. The development Mac had Docker
Desktop installed. Docker prepared the API archive.

The signed disk image was 576,931,480 bytes, SHA-256
`f8064145f993f3627ecb20ef5c5d0e68ef33af1de25f2d484df6839f7fc81fff`.
Its compressed base and workspace media occupied 583,552 KiB in the
mounted app. The new writable guest disk occupied 3,685,704 KiB following
the first run. One cold run from the read-only mount took 179.20 s from
process start through guest shutdown with a hand-written fixture. A fresh
run with the Mac ReleaseGate fixture took 207.33 s. Its first attempt
failed because the ISO kept the host-only permissions on the permit. The
fixed fixture makes its status readable by the guest API user inside the
private ISO. Its SHA-256 was
`07e66b53ac1356525a5ef32cd43bfdf84e9e540af65268adc7bfd6769d314f63`;
an independent fresh run passed in 209.40 s. A failed run of an earlier build
spent about 120 s before cloud-init's network phase on a guest that had
only loopback. These are component measurements on the development Mac.
Public sign-in to an interactive board and combined host/guest peak and
idle costs remain unmeasured.

Without a permit the stock hosted API refused startup before it created
the workspace database. With the separately mounted fixture for the synthetic build,
it served health (200), refused the local setup-state read (404), denied
anonymous board access (401) and queried the database as `leverage_api`
for an unissued owner session. The native host read the actual HTTP 200
health response over virtio before the guest shut down.

The API archive was built from `e99eff47` in hosted mode with a synthetic
build UUID. Its transferred SHA-256 was
`8c114c30b64366b0b68a1e9d71e7f37cf0cf6f3b7e88f9749ebb036aa37b5006`.
It exercised neither the public manifest transport nor hosted account
redemption. Notarization, public-app integration, clean physical Mac
qualification, fresh hosted sign-in, persistence, and the approved live-app
build and push remain release gates.

The strengthened package built from `a3b47748` used a clean Git export of
the API at `e99eff47`. Its signed DMG was 576,858,442 bytes, SHA-256
`e174e584aab2a500a312edcbeb047cda4c919059e8cf2f775de0f1c25df0be4a`.
The verified API archive was
`b79e81728862eff9037dade4505f4b849d23f52e05f9b6dffdaefddaab1bb807`.
The fresh Mac fixture ISO was
`c6019269a95cb1cc5836134d699fe615012b480df3f3ce1f1296a35a16583fe1`.
This run compared the same database before and after the permit,
checked that the unprivileged serving role lacked four administrative
attributes, and observed a fresh query after sending the unissued bearer.

On that run the disk occupied 3,680,384 KiB after decompression and
3,678,556 KiB before shutdown. The pristine base has a 3.5 GiB virtual
size, and the pump writes its zero blocks. The allocation includes the
expanded base. From process launch, the media and offline-install stages
started at 160 s, database startup at 174 s, the denied case at 175 s,
the allowed case at 176 s, and the role and virtio checks at 182 s.
The entire process, including shutdown, took 196.51 s.

An independent run of that image passed in 223.00 s. A later private
app run exposed a startup race shared by the diagnostic. The Unix socket
answered during PostgreSQL's temporary initialization server, which then
shut down and refused the next query. The diagnostic now waits for the
final server's loopback TCP listener before issuing SQL. The rebuilt
private disk image from `c185a2e9` was 577,213,146 bytes, SHA-256
`0ef6acc8323b93e1d0b2a5903cfc181f8b6fad340d44966d97cf8623824a972a`.

Two fresh runs of that corrected image, including an independent rerun,
reached the native HTTP 200 and all guest denial and serving-role checks.
The built copy of `guest.sh` had SHA-256
`02bf9b923b30b67efa8cf9cea286970a6f0c9dea03aa790d5898d4ca1fcea6ec`.
Earlier packages could mistake the initialization server for the final
server. The corrected package requires the TCP connection first.

| Package and lifecycle | First media | Database | Absent permit | Allowed start | Role | Host probe | Allocated at unpack / before shutdown |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Previous, independent 223.00 s | 167 s | 199 s | 203 s | 204 s | 211 s | 212 s | 3,670,080 / 3,675,848 KiB |
| Corrected, 226.90 s | 174 s | 201 s | 204 s | 205 s | 212 s | 213 s | 3,670,080 / 3,674,700 KiB |
| Corrected, independent 209.51 s | 170 s | 185 s | 187 s | 188 s | 196 s | 196 s | 3,678,272 / 3,678,676 KiB |

Times start at process launch. These are first-boot provisioning and
shutdown timings. In the retained passing 207.33 s guest's system
journal, `systemd-networkd-wait-online` started at guest uptime 1.323 s,
timed out at 121.406 s and cloud-init's final stage began at 156.407 s.
The guest had no NIC. Unpack time and the exact network wait in each
later run were not recorded separately. The host's two allocation samples
include the dense base. Their difference cannot measure growth from
installed packages. The 196.51 s run allocated fewer blocks at shutdown
than at unpack.

## Mac Task board with the managed Linux guest (December 3, 2026)

A Developer ID–signed private build of the Mac app opened its ordinary
hosted sign-in model against a fresh signed guest. The Mac ReleaseGate
read a local manifest for the synthetic release UUID. The Mac signed in
with a designated disposable account, and the unmodified hosted-mode API
redeemed the workspace grant at the deployed account service over TLS.
The guest had no network interface or host directory. Its single outbound
virtio relay connected to the fixed account host and port. The guest API
verified TLS.

The authenticated board call decoded an empty board with workspace
sequence 15. The production board model reached its loaded state. This first run used an
empty board.
Two early macOS Accessibility reads of the entire app, menus included, found
Task board, Add task, Needs you and Activity. The app signed out and its
issued hosted session was then rejected by the account service. The
private integration used its own support directory, writable guest disk
and in-memory stores. The development Mac had Docker installed.

A second operator reran the signed app from the staging directory and
confirmed the board and session revocation. A third run launched the
application directly from a read-only mount of the Developer ID disk
image. Its size was 603,341,809 bytes, SHA-256
`b74b9eaea69e40f1a3c0e0361df8970277ac9e4c5db36e216ccac28fa3675e85`.
Signatures were checked for the image, app and nested guest. The
mounted run also returned sequence 15 and the independent Mac observer
found Task board and Add task before sign-out.

The hardened private debug build came from `52844524`. The signed DMG
was 603,552,836 bytes, SHA-256
`69f6f077c5c84a2e1f94b0f210b45f5dba1a648096b24b765983202b4001ab41`.
A fresh run from its read-only mount on Mac15,14 (M3 Ultra), macOS
26.5.1 build 25F80, completed after the build cache was removed. The
observer saw the rendered Sign in form and a secure field. The driver
submitted the normal sign-in model, created one synthetic Ideas task
and verified the same ID and title in the authenticated API response
(sequence 16) and separately in the loaded board model. The observer found Task board and
Add task in that same process with the secure field gone. The issued
session was rejected after sign-out and the guest exited with status 0.
The debug process took 216 seconds through shutdown. From form
observation to the populated board marker took 27.92 seconds,
including task creation and the driver's setup and refresh work.

The signed package entry point then masked the unused network wait in
the private, NIC-free guest. Two preparations of its pinned base yielded
identical compressed bytes with SHA-256
`a55c14fe15b399f6828cd0ecabee1fb0d60b9cc874a727e248723d21a4524ed2`.
The fresh private app from packaging source 1794c923 occupied 675,028
KiB. Its disk image SHA-256 was
`a7ed09ff9044f081a778d8f36674d028194779d5294539f62919ab7cb9129c24`.
The same test from a read-only mount took 84 s through clean shutdown.
The observer saw the secure form and board labels 28 s apart. The
authenticated API reported the new task at sequence 16. The remote
session was revoked. A separate
session on the same Mac verified the disk image hash and repeated the
entire mounted flow in 107 s, including session revocation and clean
shutdown. A separate preparation of the mask on that Mac
measured 89 s through shutdown (94.87 s including observer compilation).
These are debug-process lifecycles on a development Mac.

This run exercised the hosted account's workspace grant. The private
app has no hosting client and requested no registry grant.
A customer build still needs public release authorization, notarization,
a supported Mac without Docker, restart and installed-workspace upgrade
coverage, and an approved live-app build and push. The [private
procedure](../../scripts/runtime-prototype/hosted/README.md) uses a
compile-time choice and leaves the shipped runtime selection in place.

The next package bound the clean guest and app source, ebadc443, to
the signed bundle. The new disk image SHA-256 was
`4caed56703340a4687c424cc231d9811635d98c9c9665e29de8b81f30d0a4e4a`.
The checker confirmed the read-only mount and recorded the app code
hash and its own source hashes. Its window-only Accessibility walk
found only Sign in and a secure field on the form. In the same process
it found Task board, Add task and the new task title on the board.
Both walks had zero errors and cutoffs. The authenticated API decoded
the task at sequence 16. The new session was revoked and the guest shut
down cleanly in the 93 s run. A second run requested ordinary AppKit
Quit after the observer found the task. The interrupted run confirmed
revocation and a clean guest exit. Dirty package source, a mismatched
signed guest revision and launching without the private driver inputs
were each refused.

At checker 577d5693, the normal 111 s run and the checked-in
`--quit-after-board` 120 s run found a non-minimized window and a
visible AXButton for the task under the Ideas heading. The observed
role chain was AXWindow, AXGroup, AXScrollArea, AXButton. Both runs
confirmed revocation of their own hosted session and a clean guest
exit. In Quit mode the driver reports its interrupted board observation
as a failure at the preceding row-count checkpoint. The receipt records
the requested Quit and both cleanup results. These checker and observer
SHA-256s bind the two observations:

| Checker input | SHA-256 |
| --- | --- |
| `check-app.sh` | `5e533c82a5bc7369ce0dfe61a1926435fbe331344a9fbe70b40c6ec8da48dfa3` |
| `ObserveWindow.swift` | `ed19628a7e7d869b14d10cace023deb82b9ce5a93dbd97da5e484401314fc2c8` |
| `run-observed-app.py` | `53ad74da0f5f9b4e489eace9b60beb5687d427e9f81f87e55bd8ebcc57a44d32` |

The signed private debug app uses a compiled-in manifest and a one-time
permit snapshot. The sign-in model uses memory-backed sessions, with no
subscription or hosting client. The checker launched the executable
directly. Finder, Gatekeeper, notarization and App Translocation remain
untested. The guest ran the API and PostgreSQL. Its fixed-destination
relay closes idle connections after 30 s. Clean shutdown records the
probe exit status. The checker deletes the single-boot guest disk. The earlier external observers confirmed the form and board
labels. The API and board model verified the task title at that stage.
[ADR 0032](../adr/0032-evaluate-an-app-managed-linux-runtime.md) lists
the complete remaining evaluation and release requirements.

## Signed beta.6 migration and reverse restore, December 4, 2026

An M3 Ultra running macOS 26.5.1 (25F80) used the signed beta.6 API
image on both sides. The build ID was
`4043797e-f0a1-49aa-8996-4e72a3229076` and the image configuration
digest was `sha256:97ebce62cefbd2b3818c6f33b3ec88e50fc830748b2003ed4e40bfc8bc1bec13`.
The destination ran ARM64 Ubuntu 24.04 in an Apple Virtualization guest.
The source was a disposable hosted workspace with one task, one comment,
one verified login and one interrupted login. Its backup held 18 events
and 42 migrations. With the source stopped and its volume retained,
a fresh Docker-free Linux guest restored the dump. The compared workspace,
task, comment, credential, event and migration rows matched. Replay passed.

After fresh hosted sign-in, an HTTP client added a second comment through
the guest API.
With the guest writers stopped, a fresh backup contained 19 events.
A separate rollback volume refused a truncated archive, then restored
the intact archive after guest shutdown. Both comments, credential states
and all 19 events matched the guest snapshot. Replay and audit passed.
The four beta.6 services restarted on the recovery volume. An HTTP
client read the board after another hosted sign-in.
After stopping the rollback copy, the unmodified signed beta.6 app was
launched against the retired project. It detected its original volume
and refused startup because its database password was held separately.
No original or rollback container started, and the guest stayed stopped.
The evidence came from the board read, row comparison and event replay.
Seat and scheduled-job continuity were outside this fixture.

This exercised the released restore command on an isolated Mac fixture.
The [new staging command](../DEPLOY.md#staging-a-runtime-change-in-a-developer-rehearsal)
was exercised separately in Rails
production mode in a disposable PostgreSQL cluster. It refused the beta.6
dump with 42 migrations. An independent copy was upgraded to the current
43 migrations and backed up. Staging that dump restored both comments and
all 19 events, cleared the copied backup history and passed replay and
audit. A second staging attempt refused the occupied destination.

## Installed beta source handoff, December 4, 2026

The [operator command](../DEPLOY.md#preparing-an-installed-beta-workspace-for-a-candidate-runtime)
was exercised on disposable support folders and Compose projects on the
same Mac. A prepared beta.6 source with 18 events reopened on its original
volume after cancellation. Direct staging from its 42 migrations into a
candidate with 43 failed as required.

A separate copy started all four beta.6 services. The unmodified signed
beta.7 Mac app (build `03fa8a16-50ce-4279-bd89-059f417766e6`) opened
the existing support folder, obtained its release permit, wrote the
before-upgrade backup and upgraded the same volume to 43 migrations.
All four services ran and the workspace retained 18 events. After the
app quit, the source command fenced and exported that volume.
The candidate's restore verified the archive and event high-water mark.
In the receipt-based rehearsal, PostgreSQL refused connections from the
database owner until the source named the exact verified destination.
Wrong cluster, database and build receipts were refused for the same
source export. Repeating staging after losing the receipt returned the
same stage ID. Repeating enablement after handoff reopened the same
database without restoring it again.

This run used disposable Compose projects for the target and recovery
databases. The target recorded a second comment through the transitions
engine. Reverse restore recovered the comment and 19 events on a third
volume, with replay and audit passing. While all four recovery services
were active, the signed beta.6 and beta.7 apps each reopened the original
support folder and refused to start the retired project. A separate interruption test used the 19-event recovery
volume as its source. It killed the source command immediately after
PostgreSQL stopped and before its container was removed. Retrying
completed the fence. Cancellation restored the environment and that
volume reopened with 19 events. The original 18-event volume stayed
retired. An earlier Rails test used a mismatched, cached image and was
repeated on the checkout-built image. The final project inventory in
the earlier rehearsal was checked separately after correcting its
project filter.

Import through the signed managed guest launcher, a shared Docker engine
restart, post-write recovery through the app and the clean-hardware gates
remain open.

## Native workspace resources against the beta, December 6, 2026

Subtask 1.1 sets the beta's figures from the same Mac as the comparison
budgets. The signed beta.9 app as published ran its native workspace on
a fresh support folder on the shared development Mac (Apple M3 Ultra,
macOS 26.5.1), started with the app's own arguments. A sampler read every
process of the bundle's tree about once a second: 820 samples over
834 s. The workspace was seeded through a stand-in for the hosted account
and the API's own routes; the GUI and hosted sign-in were not measured.

| Budget | Beta on this Mac | Native beta.9 | Result |
| --- | --- | --- | --- |
| Idle memory | 516.0 MiB, four containers' working set | 482.6 MiB median summed RSS, 600 s | Pass |
| Idle CPU | 4.57% | 0.30% of one core on average, p95 3% | Pass |
| Start of an existing workspace | Not measured; the only beta start, 9.67 s, was a fresh volume | 5.49 s to `/v1/health` 200 | No beta figure; baseline |
| Start of a new workspace | 9.67 s, warm images and a fresh volume | 10.05 s, with `initdb` and seed | 0.38 s over |
| Installed size | 208.6 MiB app and 2.10 GiB Docker Desktop | 637 MiB app | Pass; 428 MiB over the beta app alone |
| Peak memory and CPU | Not measured | 677.5 MiB and 129% under load; 797.1 MiB during `bin/backup --once` | Baseline |

The load was 40 tasks taken from the form to Done by a builder and a
reviewer over HTTP, with four owner readers: 156 calls a second for
26.9 s, without errors. An upgrade, with migration 44 undone, reached
health in 7.66 s after its verified backup and staging replay.

At idle the three Rails processes hold most of the memory: the sweep
133 MiB, Puma 129 MiB and the backup 126 MiB, against 56 MiB for the
PostgreSQL children.

The two sides are measured differently. Summed RSS counts shared pages
in each process; the beta's working set leaves out the Docker VM and
Docker Desktop's own 1.45 GiB. The beta's idle figures are the median of
nine Docker samples over 30 s with the board open, not a 600 s median. The host was busy with other sessions'
Docker tests (load 7 to 11 of 28 cores, no memory pressure), so the
times may be long, and peaks shorter than a second may be missed. A
dedicated idle Mac and a clean macOS 14 run remain open. The two
overruns wait for the owner in
[IMPLEMENTATION.md](../IMPLEMENTATION.md#waiting-for-the-owner).
