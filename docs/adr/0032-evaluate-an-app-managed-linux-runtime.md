# 0032. Evaluate an app-managed Linux runtime

Status: Accepted

Accepted on 4 December 2026: the native workspace is the Docker-free
default.

## Context

The beta owner wants the workspace and live-app builds to work on a Mac
without Docker Desktop, its CLI or its engine. The owner approved this
as a separate milestone on December 3. Developers and CI may use Docker
to build or package Leverage. Today Compose starts the
workspace services and the helper builds and pushes the image the owner
approves. The current release uses [ADR 0004](0004-one-app-bundle-for-the-first-run.md)
and [ADR 0019](0019-mac-release-disk-images.md).

## Decision

The Docker-free release runs the workspace natively. It bundles a signed
Ruby/Rails/PostgreSQL runtime and starts no workspace VM. Live-app builds
use the separate on-demand Linux builder and trusted pusher (#323). The
managed Linux workspace guest stays a private fallback and is not
shipped.

The decision rests on measurements from one shared 96 GiB M3 Ultra. The
native build opened sign-in in about 10 s, against 46 s for the managed
guest. Its installer is 482 MB; the guest's is 996 MB. It holds no
idle VM memory, which matters for the 8 GB M1 Macs the owner kept in
support. It also has one fewer guest OS image to patch. The builder VM
runs only while an image is built. Both runtimes passed the workspace
rehearsal. Neither has passed the full release acceptance below.
The default changes only when the native build does. An existing Docker
beta workspace moves into the native runtime through the fenced handoff
in [`runtime_handoff.rb`](../../api/lib/leverage/runtime_handoff.rb).

## Options compared

Compare a signed managed Linux workspace guest with a signed native
Ruby/Rails/PostgreSQL workspace. Both candidates use a separate,
on-demand Linux builder and a trusted pusher. Keep the OCI artifact
through approval, isolate the builder from the workspace and keep
backups outside the workspace guest. Neither candidate has passed the
full criteria. Until the native build passes, the shipping default stays in place.
[Measurement record](../beta-setup/runtime-evaluation.md)

The [signed diagnostic](../beta-setup/runtime-evaluation.md#signed-hosted-workspace-diagnostic-december-3-2026)
ran the hosted API from read-only package media with a synthetic permit.
The private debug Mac app exercised ordinary hosted sign-in and grant
redemption with a compiled-in manifest, memory stores and no hosted-app
or subscription client. The signed and notarized customer app, public
release authorization, Keychain-backed binding and clean hardware remain
open.

## Comparison

On December 4 the private signed candidate and stock beta.7 each
completed one matched run on the shared 96 GiB M3 Ultra. The first-launch
budget runs from opening the app to the interactive board. Both runs were
LaunchServices opens, not a Finder open of a quarantined download:
quarantine and Gatekeeper were unrecorded, the candidate was not
notarized, and the Mac was not restarted. The managed candidate overran
that baseline by **29.483 s cold** and **8.393 s on warm reopen**. Cold
open to the form alone took 29.473 s longer in the matched run. A separate
candidate run reached the form in 76.915 s, which is 65.373 s longer than
the beta's matched 11.542 s. The beta was not rerun, and whether that
candidate run had a fresh support folder is unrecorded. The candidate's
cold time includes first-run base expansion. The beta started with Docker
Desktop and Engine running and images present. Desktop start and loading
missing images are outside these timings.

| Cost | Stock beta.7 | Docker services and shared host measurements | Private candidate |
| --- | --- | --- | --- |
| Download, bytes | 171,608,551 | 573,592,444 for Desktop, before image transfers | 996,084,131 |
| Installed apps, allocated KiB | 219,804 | 2,202,852 for Desktop | 1,064,596 |
| First-run data | 1,120 KiB host support | 70,432 KiB PostgreSQL at board, plus shared images and VM disk | 2,063,856 KiB closed support |
| Cold open to form | 11.542 s | Engine already up | 41.015 s matched, 76.915 s in a separate run |
| Cold open to board, including form entry | 16.965 s | Engine already up | 46.448 s matched, unmeasured in the separate run |
| Sign in click to interactive board | 3.420 s | Included | 3.273 s |
| Warm reopen to board | 4.957 s | Four services stayed up after Quit | 13.350 s, VM restarted |
| Board median memory and CPU | App 164.5 MiB RSS, 15.15% CPU. Four beta containers 516.0 MiB working set, 4.57% CPU (9 samples) | Shared Desktop host 1.45 GiB RSS, 10.30% CPU. Shared VM 40.35 GiB RSS, 135.35% CPU | App plus workspace VM 2,835.0 MiB and 25.50% |
| Board plus web-app build, peak RSS | Unmeasured | Unmeasured | 4.608 GiB across app, worker and both VMs |

For a user with Desktop, the candidate adds 786.28 MiB to the app
download and 824.99 MiB to the installed app. For a user starting
without Docker the candidate installer is 239.26 MiB larger than the beta
and Docker Desktop installers combined. Additional beta image downloads reduce that
difference. Its installed app uses 1.30 GiB less than those two bundles
before either workspace starts. Counting its closed support folder, the
candidate's app and data (3,128,452 KiB) exceed an upper-bound estimate of
the beta's share (about 908,980 KiB, with both images counted at twice their
logical size) by roughly 2.1 GiB or more for a user who already has
Desktop. Total first-run disk and all-process memory and CPU
differences remain undetermined. The only memory data are summed RSS on
the 96 GiB Mac. The shared Docker VM also served 39–42
unrelated containers and its RSS includes the beta's working sets.
[Exact builds, samples and inclusion boundaries](../beta-setup/runtime-evaluation.md#signed-beta7-and-managed-candidate-december-4-2026)

A separate signed native installer (481,780,129 bytes) opened its
hosted sign-in form in 9.980 s on the same Mac. Entering credentials
through reaching the interactive board took 5.256 s. The clocks were
separate, so its cold open-to-board time is unknown, at least 15.236 s
plus an untimed gap. It is Developer ID signed and was not notarized.
Warm reopen to the board with the saved task visible took 6.678 s. That
endpoint waits for the saved task and includes a PostgreSQL restart,
while the beta's services stayed up, so it is not matched with the
beta's 4.957 s board-only endpoint. Its installed app used 664,304 KiB,
444,500 KiB more than the beta app. The test created a task, which
survived Quit and reopen. The task was not completed, so the stand-in
task gate remains open. The board run has no sustained idle or peak
memory and CPU samples. The native workspace still needs the Linux
builder for live apps, and no live-app build was run on this native
build.
[Native build and timing endpoints](../beta-setup/runtime-evaluation.md#signed-native-workspace-with-hosted-sign-in)

The earlier diagnostic runs below used different endpoints.

On the same M3 Ultra, the released beta.6 took 11.515 seconds from the
Sign in click to the Task board and Add task, including a manual Set up
later action. In 12 samples after the board opened, the Mac app and its
descendants used 159.59–160.84 MiB summed RSS, and the four workspace
containers reported 542.38–586.78 MiB combined working set. Those
samples exclude the shared Docker VM. The signed app occupied 215,024
KiB. The signed private workspace app occupied 675,028 KiB, an
increase of 460,004 KiB for the app bundle alone. The managed builder
is a separate package. For the strict ebadc443 debug app, `du -sk` measured 675,036 KiB total,
583,080 KiB in the nested guest and 91,948 KiB in `Contents/MacOS`. The two
app bundles contain different binaries and services.

The sampled private debug image (a7ed09ff, source 1794c923) ran the
API and PostgreSQL in a 2 GiB guest. The beta.6 sample also included
sweep and backup. The host was Mac15,14, macOS 26.5.1 (25F80), 96 GiB. During a
25-second hold of the observed Task board, 24 samples showed
204.42–204.83 MiB RSS in the Mac app tree and 2,641.97–2,642.05 MiB RSS
in its dedicated Virtualization service. The largest combined sample
across the run was 2,846.92 MiB. The sampler identified the service by
its open disposable guest disk and excluded other VMs. Summed RSS can
count shared pages twice. These values, the beta's container working
sets and whole-machine idle have different accounting boundaries.

The table describes the earlier component builds. Some cells cite the
December 4 builds, and the migration rehearsal is identified separately.

| Option | Measured size | First launch | Peak | Idle | Runtimes and updates | Workspace / live-app rehearsal |
| --- | --- | --- | --- | --- | --- | --- |
| Shipping Compose or interim guided Docker download | App 208.6 MiB (0.1.0 build 138); Desktop 2.10 GiB excluding VM | Not measured; development health 9.67 s | Not measured | Not measured; containers sampled at 372.31 MiB | 1 runtime: Desktop supplies the workspace, builder and pusher. Docker maintains Desktop; Leverage pins its images | Docker-free gate does not apply; shipped live-app path uses Docker |
| Native workspace with builder guest | PG 17.10 keg 78,480 KiB excluding dependency closure; measured PostgreSQL and Ruby binaries target macOS 26 | Not measured; cluster init 0.90 s, server start 0.12 s | Not measured | Not measured; postmaster alone 24,112 KiB RSS | 2 runtimes: native workspace and Linux builder. Maintain Ruby, gems and PostgreSQL plus guest, BuildKit, runc and pusher | PostgreSQL restore in this component probe; the later signed native workspace reached the board as described above |
| Managed Linux workspace and isolated builder | Earlier signed diagnostic DMG 577,213,146 bytes. An earlier signed guest allocated 3,680,384 KiB after densely unpacking the zero blocks. Earlier bare guest download 223,870,976 bytes, disk 610.3 MiB fresh and 769,812 KiB after build | Public first launch unmeasured. Signed diagnostic cold process through shutdown 179.20–226.90 s over seven runs on three packages (six with the Mac fixture, 196.51–226.90 s). This includes base expansion and guest provisioning. One passing guest spent 120.08 s waiting for a network. Earlier cold SSH 8.29–14.73 s. One-off direct VZ lifecycle 157.21 s from launch through checks and exit, with no stage timings | Not measured | Not measured; bare guest sampled at 231 MiB | The measured signed package ships distinct workspace and builder bases. Ubuntu superseded the pinned nftables build during rehearsal. Maintain the guest/kernel, workspace OCI runner/images, BuildKit, runc and pusher | A fresh guest using development sign-in retained a completed stand-in task through both restart types. Synthetic two-task restore and rollback before target writes. Target ran PostgreSQL and API with fresh secrets. Target sweep, backup and restoration of signed, sealed or hosted state untested. A [beta.6 reverse restore](https://github.com/yuric/leverage/pull/316) recovered a guest-side write. A [private helper](../beta-setup/runtime-evaluation.md#a-tasks-own-files-in-the-private-helper-december-4-2026) pushed and deployed a submitted static site from a beta.6 Compose workspace using an operator-run Lima worker. Public packaging, the Docker-free shipped helper and hosting-side refusal checks remain open |
| Apple container tools | Not measured | Not measured | Not measured | Not measured | VM per container; count depends on service layout. Maintain the CLI, library, kernel and images | Desk evaluation; integration unattempted |
| Hosted image building | Not measured | Not measured | Not measured | Not measured | At least 2 runtimes: local workspace and remote builder. Update both and the pusher | Desk evaluation; integration unattempted |

Establish patch cadence, image rebuild, signing and rollback effort for
each maintained component during prototyping. Measure updater work before
choosing either candidate. Guided download is interim only. Redistribution requires verified rights
and user acceptance. Hosted building sends owner context to a service and
requires a separate owner decision. The Apple tools exceed the macOS 14
floor. [Docker terms](https://www.docker.com/legal/docker-subscription-service-agreement/)
and [component measurements and platform sources](../beta-setup/runtime-evaluation.md).

Both candidates would use the same builder and pusher. The December 4
[static-site push](../beta-setup/runtime-evaluation.md#production-static-site-push-december-4-2026)
reached ECR after approval in a beta.6 Compose workspace. Neither candidate
workspace took part. The later task-file deployment used the same Compose
workspace configuration and a private helper with an operator-run worker.
The released beta.6 and beta.7 apps require Docker.

The direct static-site builder is separate from the workspace timings in
the table. Its retained masked specimen took 44.80 and 47.89 s from
launch through guest exit. Separately prepared masked copies took 49.14
and 59.36 s; their run-time package identity was not recorded. The
retained unmasked package path took 160.79 and 167.63 s. Its original
clean build revision was not captured. Each cold run expanded about
3.5 GiB. Both retained builders used the hardened virtualization
entitlement. Rebuild and re-sign the masked derivative when its pinned
base changes. [Builder measurements and package hashes](../beta-setup/runtime-evaluation.md#separate-signed-static-site-builder-december-3-2026)

## Durability and rollback

After a forced stop one guest failed to answer SSH within 70 s. Its cause
and recovery remain unknown. A fresh-instance retry preserved a flushed
marker. [Follow-up](../beta-setup/runtime-evaluation.md#forced-restart-follow-up)
Restart cleared the first staged layout in
`/tmp`. Another layout in `/var/tmp` survived a graceful restart only.
Rebuilding produced a different digest. One cached static image matched
after push to a local unauthenticated registry. Its initial 404 showed
absence only. A separate one-off local-adapter probe observed no workspace
deploy request before approval. The local registry refused an anonymous
push with 401 and accepted both artifacts using its password. The hosting
controller refused deployment of the alternate digest. The checkout includes the [static-site direct VZ builder and local
approval fixture](../../scripts/runtime-prototype/builder/README.md).
Docker hosts its control-plane fixtures on the development Mac. The
local workspace refused a premature helper start. The fixture created
its registry password before approval. Whether hosting will issue a
grant before approval remains untested. The [December 4 scoped push](../beta-setup/runtime-evaluation.md#production-static-site-push-december-4-2026)
used a standalone client to obtain a production grant after workspace
approval and verified the static-site ECR manifest. On December 4 the owner chose to keep approval on the Mac. The workspace
records the decision, then the helper requests upload access for that digest.
Hosting enforces the grant, repository scope and digest. Release checks
must establish that before approval the workspace issues no deploy request
and the shipping helper makes no grant or upload request. The cross-repository
refusal remains unverified. A [separate private web-app build](../beta-setup/runtime-evaluation.md#private-offline-web-app-build-december-4-2026)
also returned a verified image after its isolated health check. [Developer observations](../beta-setup/runtime-evaluation.md)

The private diagnostic has a two-launch rehearsal for a retained disk and
EFI store. It compares the fixture task and its event history before any
task write on reopen. Hosted sign-in stays in memory for each launch.
[Private rehearsal procedure](../../scripts/runtime-prototype/hosted/README.md#verify-a-task-survives-a-private-reopen)

Prototype a durable workspace data disk and external backups. Keep pending
OCI layouts and their digests in private, atomically written host storage.
If the retained artifact is lost, the owner can start a fresh review and
approval in the same task, even after deployment started (FR-180).

The [developer staging command](../DEPLOY.md#staging-a-runtime-change-in-a-developer-rehearsal) requires an unused destination
and matching applied migrations, then publishes by rename after replay.
The [signed beta.6 round trip](../beta-setup/runtime-evaluation.md#signed-beta6-migration-and-reverse-restore-december-4-2026)
recovered an additional guest-side comment using the released restore.

Cut over in a same-schema release. Freeze old writes, verify the final
dump, and stop and remove the old Compose project's API, sweep, backup
and database containers while keeping the volume. Fence the retired
startup path before enabling the staged target. The old project cannot
bind the port, sweep, or write or prune target dumps, even when Docker
or the old app restarts. Give source and target separate backup
directories and retain source backups. Only the owner can remove
the source volume.

A dated backup can be restored for read-only inspection while Docker is
unavailable. Defer writable cutover until the source can be fenced.
A new flag ignored by an older beta is insufficient. Reopen a retired
beta against its original data, restart Docker after backup-based staging,
and have the new client verify the expected server identity before use.
Keep the target locked if exclusive ownership cannot be proved.

Rehearse a crash or disk-full error during dump, restore, verification,
fencing and enablement. On relaunch, resume from a durable checkpoint;
the source data survives and exactly one verified runtime can accept
writes. Hold API writes, sweep and backup on the target until its event
high-water mark matches the last verified dump and the source is fenced.
After any target writer is enabled, use reverse restore for rollback.
The candidate's recovery tool maps a separately restored, checked data
volume into a dedicated Compose project. This recovery path still needs
the retained Compose runtime. Never point the retired beta at a staging
volume it cannot identify.

Before new writes, rollback can restart the source after stopping
the target. After new writes, freeze and stop the target, dump and verify
the latest workspace, and restore it to a separate compatible Compose
staging volume. Replay and audit that copy before reopening the source
endpoint. Keep both original volumes intact. Refuse reverse restore if
schema compatibility, replay, backup provenance or single-writer
ownership cannot be proved. Keep the target recoverable and roll forward
under those conditions. Rehearse a Docker restart after cutover and
after rollback. [Migration cases and evidence](../beta-setup/runtime-evaluation.md#remaining-rehearsal-cases)

## Acceptance before a default changes

**Evaluation acceptance.** The ADR compares measured costs and records
which options passed both workspace and live-app rehearsals. If none
passes, return the measured trade-offs to the owner. A guided Docker
download is an interim option only. Measure the exact beta and each
candidate on the same idle Mac, including Docker Desktop VM overhead,
peak and steady memory and CPU, installed size and disk growth, with the
same endpoints. The peak and idle budgets are not yet established.
The December 4 results are one matched run on a shared 96 GiB Mac and do
not set them.

**Rehearsal status.** Neither option has completed the rehearsals in
subtask 3 or passed the Docker-free release acceptance below. The app-managed
Linux VM passed a workspace rehearsal (sign-in, the board and a task that
survived quit and reopen) and one [installed live-app task](../beta-setup/runtime-evaluation.md#installed-managed-candidate-task-december-5-2026)
on private signed build `d325c28b`, not the December 4 matched build. In
that run the Mac had Docker installed but denied to the app. The receipt
records no account token or registry write before the owner's approval, a
push grant and deploy bound to the approved digest, and a registry manifest
with that digest, against a loopback registry and stand-in hosting. It did
not exercise refusals. [Automated tests](../beta-setup/runtime-evaluation.md#live-app-push-refusals-in-automated-tests-december-5-2026)
show the workspace refusing a deploy before approval, the helper and
hosting refusing a different digest, and each grant's credentials scoped
to its own repository. They used fakes and stubbed AWS clients, so ECR's
refusal of an upload without a grant and IAM's refusal of a
cross-repository push are not observed. Hosting does not refuse a grant
before the workspace approval: it has no record of approvals, so a holder
of the owner's hosted session token can obtain a grant and push without
the Mac approval. The owner accepted this for beta on 5 December 2026,
on condition that hosting checks the approval before general availability.
[#343](https://github.com/yuric/leverage/issues/343) tracks hosting
verifying the owner's approval before general availability or any
invitation beyond the beta. Failed migration, permits, offline unlock, sweep and
backup remain open. The
native Ruby and PostgreSQL bundle passed the workspace rehearsal only, with
no Docker socket or VM disk open. It has no live-app build rehearsal of its
own and would use the same Linux builder.

**Docker-free release acceptance.** On a supported Mac without Docker, open the public build,
sign in, open the board, complete a stand-in task, quit and relaunch with
the task intact. On the same Mac, build a live app with Docker Desktop,
Docker CLI and Docker Engine absent. Verify that pushing before approval is refused, the registry
manifest digest matches the digest the owner approved, and a different
digest is refused on the disposable rehearsal target. Include this result in the runtime decision.

Time a quarantined, notarized download opened from Finder on clean Apple Silicon Macs
with macOS 14.x and macOS 26.5.1 (25F80). Record the exact 14.x build.
The owner retained support for 8 GB M1 Macs and waived the physical
8 GB M1 release check on December 4. 8 GB M1 behavior (memory, swap,
launch and build) is unmeasured. Keep the board open during the live-app
build and record memory pressure, swap and compression on the test
machine.

Verify Docker Desktop, its CLI, engines, contexts and sockets are absent
on a fresh machine. Use the [Docker call-site inventory](../beta-setup/runtime-evaluation.md#docker-call-site-inventory)
to prove every shipped and operator path with the replacement runtime.
Test these source states separately:

- **No Docker installation.** Start the signed public candidate from a
  clean supported Mac and complete both workspace and live-app acceptance.
- **Beta with Docker running.** Upgrade a populated workspace and exercise
  the same-schema cutover and rollback above.
- **Beta with Docker stopped or removed.** Recover the source via restart
  and Retry or a verified dated backup acknowledged by the owner.
  A backup alone permits read-only staging. Defer writable cutover until
  the original engine and older app startup can be fenced and rechecked.
- **Upgraded Mac after Docker starts again.** Confirm only the target
  serves the endpoint, runs sweep and backs up. Confirm the same
  exclusivity in the opposite direction after rollback.

Also exercise release permits, hosted binding, offline unlock and expiry,
a restricted database role, restore, replay, forced stop, and builder
storage and network isolation. Use the production approval protocol
with a disposable registry and deployment target. Item 1 remains open.
