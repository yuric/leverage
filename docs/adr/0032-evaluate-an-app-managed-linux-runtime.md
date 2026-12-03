# 0032. Evaluate an app-managed Linux runtime

Status: Proposed

## Context

The beta owner wants the workspace and live-app builds to work on a Mac
without Docker Desktop, its CLI or its engine. Today Compose starts the
workspace services and the helper builds and pushes the image the owner
approves. The current release uses [ADR 0004](0004-one-app-bundle-for-the-first-run.md)
and [ADR 0019](0019-mac-release-disk-images.md).

## Proposed decision

Prototype one app-managed Linux guest for the existing workspace services
and an isolated, on-demand build worker. Keep the resulting OCI image in
durable storage through approval and push that exact manifest using the
scoped grant. Isolate the builder from workspace data, secrets and release
permits. Keep backups outside the guest disk.

The proposal does not change the shipping default. Compare a signed guest
prototype and a signed native Ruby/Rails/PostgreSQL bundle with an isolated
Linux builder before choosing a release runtime. Both require packaging,
updates, migration and recovery work. The measurements so far cover
components. Neither candidate has passed the complete clean-Mac criteria.
[Measurement record](../beta-setup/runtime-evaluation.md)

## Comparison

The beta and candidates lack comparable budgets. First launch means public
sign-in to interactive board. Peak and steady idle include all host and
guest processes. Component timings below use different endpoints.

| Option | Measured size | First launch | Peak | Idle | Runtimes and updates | Workspace / live-app rehearsal |
| --- | --- | --- | --- | --- | --- | --- |
| Shipping Compose or interim guided Docker download | App 208.6 MiB; Desktop 2.10 GiB excluding VM | Not measured; development health 9.67 s | Not measured | Not measured; containers sampled at 372.31 MiB | App and images; one externally updated Desktop engine/VM supplies workspace, builder and pusher | Docker-free workspace not passed / live app not passed |
| Native workspace with builder guest | PG 17.10 keg 78,480 KiB excluding dependency closure | Not measured; cluster init 0.90 s, server start 0.12 s | Not measured | Not measured; postmaster alone 24,112 KiB RSS | Native Ruby/gems/PG and supervisor; one separately updated Linux builder with BuildKit/runc, trusted pusher | Native restore only, workspace not passed / live app not passed |
| Managed Linux workspace and isolated builder | Guest download 223,870,976 bytes; allocated disk 610.3 MiB fresh, 769,812 KiB after build | Not measured; cold SSH 8.29–14.73 s | Not measured | Not measured; bare guest sampled at 231 MiB | Two guest instances can share one pinned base; maintain workspace OCI runner/images, builder BuildKit/runc and trusted pusher | Workspace not passed / static local push only, live app not passed |
| Apple container tools | Not measured | Not measured | Not measured | Not measured | Per-container VMs; CLI, library, kernel and images require updates; pusher integration untested | Workspace not passed / live app not passed |
| Hosted image building | Not measured | Not measured | Not measured | Not measured | Needs a local workspace runtime plus remote builder and pusher; instance count depends on topology | Workspace not passed / live app not passed |

Guided download is interim only. Redistribution requires verified rights
and user acceptance. Hosted building sends owner context to a service and
requires a separate owner decision. The Apple tools exceed the macOS 14
floor. [Docker terms](https://www.docker.com/legal/docker-subscription-service-agreement/)
and [component measurements and platform sources](../beta-setup/runtime-evaluation.md).

## Durability and rollback

After a forced stop one guest failed to answer SSH within 70 s. Its cause
and recovery are unknown. Restart cleared the first staged layout in
`/tmp`. Another layout in `/var/tmp` survived a graceful restart only.
Rebuilding produced a different digest. One cached static image matched
after push to a local unauthenticated registry. Its initial 404 showed
absence only. The real approval and scoped push remain untested.

Prototype a separate durable workspace data disk and backups outside the
guest, independent of replaceable boot images. A daily backup alone risks
a nominal 24 hours of writes. Stage upgrades with writes stopped and the
source intact until target checks pass. Roll back before enabling writes;
after new writes, reconcile them before reverting. Retain pending OCI
layouts and digest metadata in private, atomically persisted host storage
controlled by the trusted pusher. If the layout is lost, invalidate the
approval and require a new approval for the new artifact.

## Acceptance before a default changes

**Evaluation acceptance.** The ADR compares measured costs and records
which options passed both workspace and live-app rehearsals. If none
passes, return the measured trade-offs to the owner. A guided Docker
download is an interim option only.

**Docker-free release acceptance.** On a supported Mac without Docker, open the public build,
sign in, open the board, complete a stand-in task, quit and relaunch with
the task intact. On the same Mac, build a live app with Docker Desktop,
Docker CLI and Docker Engine absent. Verify that pushing before approval is refused, the registry
manifest digest matches the digest the owner approved, and a different
digest is refused on the disposable rehearsal target. Include this result in the runtime decision.

Run the signed and notarized public build on clean Apple Silicon Macs
with macOS 14.x and current macOS. Include an 8 GB M1 test configuration.
The deployment instructions specify no RAM minimum. Confirm the supported
minimum with the owner. Existing measurements cover only 96 GiB on
macOS 26.5.1. Measure the exact beta and each signed candidate on the
same idle hardware, including Desktop VM overhead, cold/warm launch,
peak and steady memory/CPU, download, installed size and disk growth.

Verify Desktop, its CLI, and local or remote engines, contexts and sockets
are absent. Check PATH, the Docker.app bundled CLI, /usr/local/bin/docker,
/opt/homebrew/bin/docker and the user .docker/bin/docker. Unset
`LEVERAGE_DOCKER_PATH` and `LEVERAGE_TOOL_DIR`. Exercise the production
lookup, fresh install, stopped-source prompt and Retry, populated upgrade,
release permits, hosted binding, offline unlock/expiry, loopback-only API,
restricted database role, sweep, daily backup, restore and target replay.
Recover from forced stop and interrupted migration. Check approved static
and Node builds, artifact durability and builder isolation through the
production hosting protocol on a disposable target. Item 1 remains open.
