# Docker-free workspace guest rehearsal

Run the stock workspace services in a throwaway Apple Virtualization Linux
guest and check the Task board, timer sweep, backup and restart.

The launcher uses Lima 2.3.0 and Python 3 on an Apple Silicon development
Mac. It imports ARM64 OCI images with Ubuntu's packaged containerd and runc.
The default restart mode uses the prepared archives without invoking
Docker Desktop, CLI or Engine. The optional migration mode uses local
Docker for its Compose source. The guest uses its own network, root disk
and OCI namespace. The Mac reaches the API
through a temporary loopback-only SSH tunnel. Lima's development SSH
connection is loopback-only as well. The guest's firewall blocks both
the API and database over non-loopback interfaces.

## Prepare artifacts on a build machine

Use the Ubuntu ARM64 minimal image from the
[Lima 2.3.0 template](https://github.com/lima-vm/lima/blob/v2.3.0/templates/_images/ubuntu-24.04.yaml).
Pick the `release-20261105` ARM64 minimal image. The launcher checks its
pinned digest and the Linux ARM64 PostgreSQL manifest selected from the
[multi-platform index pinned by Compose](../../compose.yaml). The index
entry can be checked with `docker buildx imagetools inspect --raw "$pg"`.
The guest needs access to the signed Ubuntu package indexes for the three
pinned packages and their dependencies. The rehearsal depends on those
revisions being available upstream.

Build the workspace API with its default development sign-in mode. This
creates a disposable local account and uses no hosted account or release
permit. The build machine may be the same development Mac.

```bash
docker build --platform linux/arm64 --tag leverage-api:workspace-probe api
pg='postgres:17.12-trixie@sha256:97fb53376be3e4fb1a8a61421daa69dcc3bf2fa39bda3259f5245f9a455af1a9'
docker pull --platform linux/arm64 "$pg"
docker image save --platform linux/arm64 -o postgres.tar "$pg"
docker image save --platform linux/arm64 -o api.tar leverage-api:workspace-probe
shasum -a 256 postgres.tar api.tar
```

Transfer the archives and their checksums from the build machine. On the
Apple Silicon development Mac, substitute the verified paths and SHA-256
values. The launcher creates its own private Lima configuration.

```bash
scripts/runtime-prototype/workspace-vz.sh \
  /path/to/ubuntu-24.04-minimal-cloudimg-arm64.img \
  /path/to/postgres.tar "$postgres_sha256" \
  /path/to/api.tar "$api_sha256" docker.io/library/leverage-api:workspace-probe
```

The rehearsal reads the same authenticated Task board and task after both
restarts. Immediately before forcing the guest to stop, it creates a second
task and requires the API to acknowledge it. After boot it reads both tasks
and replays and audits the event log. On each boot all four services must
remain active, the sweep must record a pass since PostgreSQL started, and
PostgreSQL must show the actual API and sweep sessions using the restricted
role.

The initial backup loop must produce a mode-0600 dump. The launcher copies
it out of the guest and verifies its SHA-256. A one-off manual restore rehearsal imported
the same artifacts into a fresh VZ guest with only PostgreSQL running,
mounted the export read-only and ran the stock
`bin/restore /backups/workspace.dump` without `--replace`. An independent
`bin/rails leverage:verify_log` replayed and audited all 16 source events.
The original synthetic local session could read its task again, and a
read-only query confirmed the reinstated database roles. This restore used
the initial backup, before the extra forced-stop task. The launcher
exports the dump once. A product backup needs an automatically maintained
destination outside the guest.

The stopped guest and dump remain under the printed private directory for
inspection. To reclaim that disk, set `LIMA_HOME` to its `lima` folder
and run `limactl delete workspace`. Delete the remaining private rehearsal
directory when finished with the dump.

## Rehearse a completed task across two guest restarts

On the development Mac with Swift installed, use the same six arguments
as the initial rehearsal and add `--core-loop`. Build the API archive from
the same checkout as the Swift client. An optional `LEVERAGE_E2E_SCRATCH`
selects a private Swift build cache to reuse between rehearsals.

```bash
scripts/runtime-prototype/workspace-vz.sh --core-loop \
  /path/to/ubuntu-24.04-minimal-cloudimg-arm64.img \
  /path/to/postgres.tar "$postgres_sha256" \
  /path/to/api.tar "$api_sha256" docker.io/library/leverage-api:workspace-probe
```

The launcher restricts its runtime path to Lima and the macOS system tools.
Swift receives an isolated environment and private home. The existing
core-loop test starts the real helper and runner with stand-ins, verifies
two work files, one failed review and one passing review, and stops both
seats. The contract includes two build criteria and an independent review
criterion.

The launcher checks the original owner's Done task, then forces the VM
off before any graceful shutdown. It rechecks after that boot and after a
second, graceful restart. The three JSON receipts must agree on the task
ID and on a SHA-256 covering task details, criteria, reviews and ordered
events. The workspace replay and audit must pass with the same event
count each time. The initial backup can predate Done. The private run
directory retains the test's synthetic credentials, logs and disk.
Remove the directory after inspecting it and deleting its stopped guest
as described above. The full Compose suite runs the secret scan separately.
Docker Desktop can still be installed and running on the development Mac.
Signed public-app launch on a supported Mac without Docker is a separate
release gate.

## Rehearse a synthetic Docker cutover

Use a local Docker engine with the containerd image store and the same
tagged, single-manifest ARM64 API image imported by the guest. Add
`--migration` before the six arguments above:

```bash
scripts/runtime-prototype/workspace-vz.sh --migration \
  /path/to/ubuntu-24.04-minimal-cloudimg-arm64.img \
  /path/to/postgres.tar "$postgres_sha256" \
  /path/to/api.tar "$api_sha256" docker.io/library/leverage-api:workspace-probe
```

The script starts a disposable Compose project with a fresh volume,
separate backup folder and random loopback endpoint. It creates a local
owner and task through the API. It then stops all source writers, verifies
and backs up the source, and removes its containers while retaining the
volume. The first restore uses a valid archive made from a separate
scratch database marked with a future schema migration. The stock restore
must reject it and leave the full target database list unchanged. The
original source volume then reopens and accepts a second Ideas task.

After a second source freeze, the stock restore loads the current dump in
the same fresh VZ database service, with the API, sweep and backup stopped.
The script checks the final source event count, high-water mark and
history hash, workspace and owner identity hashes, durable row counts,
and independent event replay before starting the target API. At cutover
there was one workspace, one owner, one project and two Ideas tasks.
Criteria, reviews and comments each had zero rows. The same local owner
session reads both task IDs, creates a third task and reads all three.
The API must use the restricted role, which cannot delete events. Replay
must pass after the target write. Cleanup removes the synthetic Compose
project and volume on success. For the retained private archives and
stopped guest, use the cleanup instructions above. On failure, the script
prints the retained source volume name and captures logs before removing
its containers.
After inspection, remove only the printed disposable volume with
`docker volume rm`.

Only PostgreSQL and the API run as services on the restored target.
Sweep and scheduled backup stay stopped. The guest generates fresh
database passwords and a new `SECRET_KEY_BASE`. It does not import the
source environment or hosting keys. Restoration of signed or sealed data
and hosted workspace access remain untested.

The private Compose project is the only source startup path. The source
stays closed after the target write. Fencing an installed older app and
reverse restore after target writes still need a populated beta rehearsal.

## Scope

Hosted sign-in, release permits, offline unlock and the separate
live-app builder remain outside this launcher. The proposed decision
lists the remaining [release gates](../../docs/adr/0032-evaluate-an-app-managed-linux-runtime.md#acceptance-before-a-default-changes).

See the [beta setup brief](https://github.com/yuric/leverage/blob/2b4f52662162cbafef493a72d4a41bc78518ea29/docs/beta-setup/PRD.md#1-start-leverage-without-a-separate-docker-installation)
and the [runtime evaluation](../../docs/beta-setup/runtime-evaluation.md).
