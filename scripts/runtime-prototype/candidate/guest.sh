#!/bin/bash
# Runs in the signed candidate guest, with no NIC. The API entrypoint
# validates the Mac's live permit before touching the workspace database.
set -euo pipefail
umask 077
finish() {
  if [[ $? != 0 ]]; then printf '\nLEVERAGE_PROBE_FAILED %s\n' "$stage" >/dev/hvc0; fi
  systemctl --no-block poweroff
}
stage=provision
phase() {
  stage=$1
  printf '\nLEVERAGE_PROBE_STAGE %s\n' "$stage" >/dev/hvc0
}
trap finish EXIT
phase clock
cd /mnt/probe-seed
modprobe vmw_vsock_virtio_transport
python3 -I guest-clock.py &
clock_pid=$!
for ((i=0; i<45; i++)); do
  if [[ -e /run/leverage-clock-ready ]]; then break; fi
  kill -0 "$clock_pid"
  sleep 1
done
test -e /run/leverage-clock-ready
phase provision
mkdir -p /run/leverage-release /run/leverage-backups
mount -t virtiofs -o ro,nodev,nosuid,noexec release-status /run/leverage-release
mount -t virtiofs -o nodev,nosuid,noexec backups /run/leverage-backups
systemctl start containerd || { dpkg -i packages/*.deb && systemctl start containerd; }
ctr=(ctr -n workspace)
pg=$(cat postgres-ref)
api=$(cat api-ref)
if ! "${ctr[@]}" images list -q | grep -Fx "$pg" >/dev/null; then
  "${ctr[@]}" images import --base-name docker.io/library/postgres --digests --platform linux/arm64 postgres.tar
fi
if ! "${ctr[@]}" images list -q | grep -Fx "$api" >/dev/null; then
  "${ctr[@]}" images import --platform linux/arm64 api.tar
fi
# containerd can leave metadata after an abrupt host shutdown. Only remove
# stopped services from this guest's own namespace. PostgreSQL recovers WAL.
test -z "$("${ctr[@]}" tasks list -q)"
containers=$("${ctr[@]}" containers list -q)
for service in db api sweep backup; do
  if grep -Fxq "$service" <<<"$containers"; then "${ctr[@]}" containers rm "$service"; fi
done
state=/var/lib/leverage-workspace
if [[ ! -d "$state" ]]; then
  tmp=$(mktemp -d /var/lib/leverage-workspace.XXXXXX)
  mkdir -m 700 "$tmp/db"
  db_password=$(openssl rand -hex 32)
  role_password=$(openssl rand -hex 32)
  secret=$(openssl rand -hex 64)
  cat >"$tmp/db.env" <<ENV
POSTGRES_USER=leverage
POSTGRES_PASSWORD=$db_password
POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256
ENV
  cat >"$tmp/backup.env" <<ENV
DATABASE_URL=postgres://leverage:$db_password@127.0.0.1:5432
SECRET_KEY_BASE=$secret
ENV
  cp "$tmp/backup.env" "$tmp/api.env"
  cat >>"$tmp/api.env" <<ENV
API_DATABASE_URL=postgres://leverage_api:$role_password@127.0.0.1:5432
LEVERAGE_API_DB_PASSWORD=$role_password
RAILS_MAX_THREADS=64
DB_POOL=32
ENV
  mv "$tmp" "$state"
fi
unit() {
  local service=$1
  shift
  systemd-run --quiet --unit="leverage-$service" --property=Type=exec "${ctr[@]}" run --rm --net-host "$@"
}
phase database
unit db --env-file "$state/db.env" --mount "type=bind,src=$state/db,dst=/var/lib/postgresql/data,options=rbind:rw" "$pg" db docker-entrypoint.sh postgres -c listen_addresses=127.0.0.1
for ((i=0; i<120; i++)); do
  if "${ctr[@]}" tasks exec --exec-id "ready-$i" db pg_isready -q -h 127.0.0.1 -U leverage -d postgres </dev/null; then break; fi
  sleep 1
done
phase api
grep -qxF '127.0.0.2 accounts.ageoflever.com' /etc/hosts || echo '127.0.0.2 accounts.ageoflever.com' >>/etc/hosts
permit=type=bind,src=/run/leverage-release,dst=/run/leverage-release,options=rbind:ro
unit api --env-file "$state/api.env" --mount "$permit" "$api" api
for ((i=0; i<90; i++)); do
  if curl -fsS --max-time 1 http://127.0.0.1:3000/v1/health >/run/health.json; then break; fi
  sleep 1
done
python3 -Ic 'import json; assert json.load(open("/run/health.json"))["status"] == "ok"'
phase workers
unit sweep --env-file "$state/api.env" --mount "$permit" "$api" sweep /rails/bin/docker-entrypoint bin/sweep
unit backup --env-file "$state/backup.env" --mount "$permit" --mount type=bind,src=/run/leverage-backups,dst=/backups,options=rbind:rw "$api" backup /rails/bin/docker-entrypoint bin/backup
python3 -I guest-bridge.py --managed &
bridge=$!
echo LEVERAGE_REHEARSAL_BRIDGE_READY >/dev/hvc0
# A failing worker takes down the VM and the next Retry reopens its disk.
clock_lost=false
while kill -0 "$bridge" 2>/dev/null; do
  if ! kill -0 "$clock_pid" 2>/dev/null; then
    clock_lost=true
    kill "$bridge"
    break
  fi
  for service in db api sweep backup; do systemctl is-active --quiet "leverage-$service"; done
  sleep 1
done
if [[ "$clock_lost" == true ]]; then wait "$bridge" || true; else wait "$bridge"; fi
# Stop clients together. Puma can still be finishing a 30-second API
# poll after the bridge closes; let it drain before stopping PostgreSQL.
wait_for_removal() {
  local limit=$1 pattern=$2 names i
  for ((i=0; i<limit; i++)); do
    names=$("${ctr[@]}" containers list -q)
    if ! grep -Eq "$pattern" <<<"$names"; then return 0; fi
    sleep 1
  done
  return 1
}
phase shutdown-workers
for service in backup sweep api; do "${ctr[@]}" tasks kill --signal SIGTERM "$service"; done
wait_for_removal 60 '^(backup|sweep|api)$'
phase shutdown-database
"${ctr[@]}" tasks kill --signal SIGINT db
wait_for_removal 30 '^db$'
test ! -e "$state/db/postmaster.pid"
if [[ "$clock_lost" == true ]]; then phase clock-lost; exit 1; fi
echo LEVERAGE_PROBE_OK >/dev/hvc0
