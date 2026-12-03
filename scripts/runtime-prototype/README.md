# Docker-free workspace guest rehearsal

Run the stock workspace services in a throwaway Apple Virtualization Linux
guest and check the Task board, timer sweep, backup and restart.

The launcher uses Lima 2.3.0 and Python 3 on an Apple Silicon development
Mac. It imports ARM64 OCI images with Ubuntu's packaged containerd and runc.
It invokes neither Docker Desktop nor the Docker CLI or engine. The guest
uses its own network, root disk and OCI namespace. The Mac reaches the API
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

## Scope

The app, release image, approval protocol and shipped startup remain
unchanged. This check does not test the hosted session, release permit,
offline unlock, migration from Docker, reverse restore or the separate
live-app builder. A customer-ready runtime still needs packaged, signed guest
supervision, a durable data disk, external backups and an authenticated
loopback route, with the existing release gates on supported Macs.

See the [beta setup brief](https://github.com/yuric/leverage/blob/2b4f52662162cbafef493a72d4a41bc78518ea29/docs/beta-setup/PRD.md#1-start-leverage-without-a-separate-docker-installation)
and the [runtime evaluation](https://github.com/yuric/leverage/pull/171).
