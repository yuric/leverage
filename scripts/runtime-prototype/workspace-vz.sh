#!/bin/bash
# Maintainer-only disposable workspace rehearsal. Run on an Apple Silicon Mac.
set -euo pipefail
umask 077

mode=restart
if [[ "${1:-}" == --migration || "${1:-}" == --core-loop ]]; then
  mode=${1#--}
  shift
fi
if [[ "$#" != 6 ]]; then
  printf 'Usage: %s [--migration|--core-loop] BASE_IMAGE PG_TAR PG_SHA256 API_TAR API_SHA256 API_REF\n' "$0" >&2
  exit 2
fi
base_image=$1
pg_archive=$2
pg_checksum=$3
api_archive=$4
api_checksum=$5
api_image=$6
pg_image='docker.io/library/postgres@sha256:e6bb6bb75193a073127c65d9b002789653507ef3db1dff4242c5a9a17cf3ed40'
base_checksum=3dc8370d923978d4b610fa7964d1b36ba040eefb43198809ca5bc8ac51777b18

if [[ "$(uname -s):$(uname -m)" != Darwin:arm64 ]]; then
  printf 'This rehearsal requires an Apple Silicon Mac.\n' >&2
  exit 1
fi
if [[ "$(limactl --version)" != 'limactl version 2.3.0' ]]; then
  printf 'This rehearsal requires Lima 2.3.0.\n' >&2
  exit 1
fi
command -v python3 >/dev/null
check_archive() {
  local actual
  actual=$(shasum -a 256 < "$1" | cut -d ' ' -f 1)
  [[ "$actual" == "$2" ]] || { printf 'Checksum mismatch for %s\n' "$1" >&2; exit 1; }
}
if [[ ! "$api_image" =~ ^docker[.]io/library/leverage-api:[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
  printf 'Expected a tagged docker.io/library/leverage-api image.\n' >&2
  exit 1
fi
check_archive "$base_image" "$base_checksum"
check_archive "$pg_archive" "$pg_checksum"
check_archive "$api_archive" "$api_checksum"

run_dir=$(mktemp -d /tmp/lv-workspace-vz.XXXXXX)
export LIMA_HOME="$run_dir/lima"
instance=workspace
if [[ "$mode" == core-loop ]]; then
  # Keep only Lima and the system tools on the runtime path, including Swift.
  lima_executable=$(command -v limactl)
  mkdir "$run_dir/bin" "$run_dir/swift-home" "$run_dir/tmp"
  ln -s "$lima_executable" "$run_dir/bin/limactl"
  export PATH="$run_dir/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  swift --version
  for command in docker docker-compose dockerd; do
    if command -v "$command"; then exit 1; fi
  done
  printf 'Host runtime PATH excludes Docker tools.\n'
  if [[ -S /var/run/docker.sock || -S "$HOME/.docker/run/docker.sock" ]]; then
    printf 'A host Docker socket is present.\n'
  else
    printf 'Neither of the two checked host Docker sockets is present.\n'
  fi
fi
printf 'Private rehearsal directory: %s\n' "$run_dir"
guest() { limactl shell "$instance" -- "$@"; }
stop() {
  guest sudo bash -se <<'GUEST'
for service in backup sweep api db; do
  signal=SIGTERM
  if [[ "$service" == db ]]; then signal=SIGINT; fi
  ctr -n workspace tasks kill --signal "$signal" "$service"
  for attempt in $(seq 1 30); do
    containers=$(ctr -n workspace containers list -q)
    if ! grep -Fxq "$service" <<< "$containers"; then break; fi
    sleep 1
  done
  if grep -Fxq "$service" <<< "$containers"; then exit 1; fi
done
test -z "$(ctr -n workspace tasks list -q)"
test -z "$(ctr -n workspace containers list -q)"
GUEST
  limactl stop "$instance"
}
cleanup() {
  if limactl list --format '{{.Status}}' "$instance" 2>/dev/null | grep -qx Running; then
    stop >/dev/null 2>&1 || limactl stop "$instance" || true
  fi
}
trap cleanup EXIT
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if [[ "$mode" == migration ]]; then
  source "$script_dir/workspace-migration.sh"
fi

python3 -I - "$base_image" "$base_checksum" > "$run_dir/guest.yaml" <<'PY'
import json
from pathlib import Path
import sys

print(json.dumps({
    "vmType": "vz",
    "arch": "aarch64",
    "images": [{"location": str(Path(sys.argv[1]).resolve()),
                "arch": "aarch64", "digest": "sha256:" + sys.argv[2]}],
    "mounts": [],
    "ssh": {"loadDotSSHPubKeys": False},
    "portForwards": [{"guestPortRange": [1, 65535], "ignore": True}],
    "containerd": {"system": False, "user": False},
}))
PY
/usr/bin/time -p limactl start --name="$instance" --plain \
  --cpus=2 --memory=2 --disk=8 --timeout=70s -y "$run_dir/guest.yaml"
guest sudo apt-get update -qq
guest sudo apt-get install -qy --no-install-recommends \
  'containerd=2.2.1-0ubuntu1~24.04.4' 'runc=1.3.4-0ubuntu1~24.04.1' 'nftables=1.0.9-1ubuntu0.2'
guest bash -lc 'umask 077; cat > "$HOME/postgres.tar"' < "$pg_archive"
guest bash -lc 'umask 077; cat > "$HOME/api.tar"' < "$api_archive"
guest bash -se -- "$pg_checksum" "$api_checksum" "$pg_image" "$api_image" <<'GUEST'
for command in docker docker-compose dockerd; do
  if command -v "$command"; then exit 1; fi
done
test ! -S /var/run/docker.sock
printf '%s  %s\n' "$1" "$HOME/postgres.tar" "$2" "$HOME/api.tar" | sha256sum --check
sudo ctr -n workspace images import --base-name docker.io/library/postgres --digests --platform linux/arm64 "$HOME/postgres.tar"
sudo ctr -n workspace images import --platform linux/arm64 "$HOME/api.tar"
sudo ctr -n workspace images ls -q | grep -Fx "$3"
sudo ctr -n workspace images ls | awk -v ref="$4" '$1 == ref {print "API OCI manifest: " $3; found=1} END {exit !found}'
rm -- "$HOME/postgres.tar" "$HOME/api.tar"
GUEST

cat > "$run_dir/guest-setup.sh" <<'GUEST'
#!/bin/bash
set -euo pipefail
umask 077
state=/var/lib/leverage-workspace-probe
install -d -m 700 "$state" "$state/db" "$state/dumps"
chown 1000:1000 "$state/dumps"
if [[ ! -e "$state/db.env" ]]; then
  owner=$(openssl rand -hex 20)
  api=$(openssl rand -hex 20)
  secret=$(openssl rand -hex 64)
  cat > "$state/db.env" <<ENV
POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256
POSTGRES_USER=leverage
POSTGRES_PASSWORD=$owner
ENV
  cat > "$state/backup.env" <<ENV
DATABASE_URL=postgres://leverage:$owner@127.0.0.1:5432
SECRET_KEY_BASE=$secret
BACKUP_DIR=/backups
ENV
  cp "$state/backup.env" "$state/api.env"
  cat >> "$state/api.env" <<ENV
API_DATABASE_URL=postgres://leverage_api:$api@127.0.0.1:5432
LEVERAGE_API_DB_PASSWORD=$api
RAILS_MAX_THREADS=64
DB_POOL=32
ENV
fi
# ctr's host networking refers to the dedicated guest. Refuse access through
# its virtual NIC as well as using a loopback-only forward on the Mac.
cat >/etc/leverage-workspace-probe.nft <<'NFT'
table inet leverage_workspace {
  chain input {
    type filter hook input priority 0; policy accept;
    iifname != "lo" tcp dport { 3000, 5432 } drop
  }
}
NFT
if ! nft list table inet leverage_workspace >/dev/null 2>&1; then
  nft -f /etc/leverage-workspace-probe.nft
fi

GUEST

cat > "$run_dir/guest-start.sh" <<'GUEST'
#!/bin/bash
set -euo pipefail
state=/var/lib/leverage-workspace-probe
pg=$1
api=$2
phase=${3:-all}
ctr=(/usr/bin/ctr -n workspace)
unit() {
  local service=$1
  shift
  systemd-run --quiet --unit="leverage-probe-$service" --property=Type=exec --property=TimeoutStopSec=30s "${ctr[@]}" run --rm --net-host "$@"
}
# Refuse to start services before the dedicated guest firewall is in place.
nft list table inet leverage_workspace >/dev/null
# ctr --rm cannot reap metadata after power loss. In this dedicated namespace,
# recover only stopped service records and never touch the bind-mounted data.
if [[ "$phase" != api ]]; then
  tasks=$("${ctr[@]}" tasks list -q)
  [[ -z "$tasks" ]]
  containers=$("${ctr[@]}" containers list -q)
  if [[ "$phase" != forced && -n "$containers" ]]; then exit 1; fi
  for service in backup sweep api db; do
    if grep -Fxq "$service" <<< "$containers"; then
      "${ctr[@]}" containers rm "$service"
    fi
  done
  unit db --env-file "$state/db.env" --mount "type=bind,src=$state/db,dst=/var/lib/postgresql/data,options=rbind:rw" "$pg" db docker-entrypoint.sh postgres -c listen_addresses=127.0.0.1
  for i in $(seq 1 120); do
    if timeout 1 bash -c 'true </dev/tcp/127.0.0.1/5432' 2>/dev/null; then break; fi
    sleep .25
  done
  timeout 1 bash -c 'true </dev/tcp/127.0.0.1/5432'
fi
if [[ "$phase" == db ]]; then exit 0; fi
unit api --env PGAPPNAME=leverage-probe-api --env-file "$state/api.env" "$api" api
for i in $(seq 1 120); do
  if curl -fsS --max-time 1 http://127.0.0.1:3000/up >/dev/null 2>&1; then break; fi
  sleep .25
done
curl -fsS --max-time 2 http://127.0.0.1:3000/v1/health
printf '\n'
if [[ "$phase" == api ]]; then exit 0; fi
unit sweep --env PGAPPNAME=leverage-probe-sweep --env-file "$state/api.env" "$api" sweep /rails/bin/docker-entrypoint bin/sweep
unit backup --env-file "$state/backup.env" --mount "type=bind,src=$state/dumps,dst=/backups,options=rbind:rw" "$api" backup /rails/bin/docker-entrypoint bin/backup

GUEST

cat > "$run_dir/journey.py" <<'PY'
import json
import os
import secrets
import sys
import urllib.request
import uuid
from pathlib import Path

os.umask(0o077)
root = Path(sys.argv[1])
url = "http://127.0.0.1:" + (root / "port").read_text().strip()
title = "Docker-free workspace restart probe"
direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def call(path, token=None, body=None):
    headers = {}
    if token:
        headers["Authorization"] = "Bearer " + token
    if body is not None:
        headers.update({"Content-Type": "application/json", "Idempotency-Key": str(uuid.uuid4())})
    value = None if body is None else json.dumps(body).encode()
    with direct.open(urllib.request.Request(url + path, value, headers), timeout=10) as response:
        return json.load(response)

receipt = root / "private-session.json"
additional_tasks = root / "private-additional-tasks.json"
added = json.loads(additional_tasks.read_text()) if additional_tasks.exists() else []
if len(sys.argv) == 3:
    title_by_action = {
        "acknowledge": "Docker-free workspace acknowledged before forced stop",
        "rollback": "Docker-free workspace acknowledged after source rollback",
        "target": "Docker-free workspace acknowledged on the restored target",
    }
    task_title = title_by_action[sys.argv[2]]
    token = json.loads(receipt.read_text())["token"]
    result = call("/v1/owner/tasks", token, body={"title": task_title, "state": "ideas"})
    assert result["outcome"] == "completed"
    added.append([result["result"]["task_id"], task_title])
    additional_tasks.write_text(json.dumps(added))
    print(f"The API acknowledged a new task ({sys.argv[2]}).")
    sys.exit(0)

assert call("/v1/health")["status"] == "ok"
if not receipt.exists():
    password_file = root / "private-password"
    if not password_file.is_file():
        password_file.write_text(secrets.token_hex(24))
    credentials = {"email_address": "vz-probe@example.invalid", "password": password_file.read_text().strip()}
    route = "/v1/owner/session" if call("/v1/owner/setup")["owner_exists"] else "/v1/owner/setup"
    setup = call(route, body=credentials)
    token = setup["result"]["session_token"]
    task_id = call("/v1/owner/tasks", token, body={"title": title, "state":"ideas"})["result"]["task_id"]
    receipt.write_text(json.dumps({"token": token, "task_id": task_id}))
else:
    saved = json.loads(receipt.read_text())
    token, task_id = saved["token"], saved["task_id"]
assert call("/v1/owner/setup")["owner_exists"]
board = json.dumps(call("/v1/owner/board", token))
tasks = [(task_id, title)] + added
for identifier, expected_title in tasks:
    assert identifier in board, "task absent from board"
    page = call("/v1/owner/tasks/" + identifier, token)
    assert expected_title in json.dumps(page), "task absent from task page"
print(f"Local API healthy; authenticated Task board and {len(tasks)} task(s) verified.")

PY

start_services() {
  guest sudo bash -s < "$run_dir/guest-setup.sh"
  /usr/bin/time -p limactl shell "$instance" -- sudo bash -s -- "$pg_image" "$api_image" "$1" < "$run_dir/guest-start.sh"
  port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  printf '%s\n' "$port" > "$run_dir/port"
  ssh -F "$LIMA_HOME/$instance/ssh.config" -o ExitOnForwardFailure=yes \
    -O forward -L "127.0.0.1:$port:127.0.0.1:3000" "lima-$instance"
}

cat > "$run_dir/check-services.sh" <<'GUEST'
#!/bin/bash
set -euo pipefail
state=/var/lib/leverage-workspace-probe
api=$1
phase=$2
assert_units() {
  # systemctl is-active with multiple units is true when any is active.
  for service in db api sweep backup; do
    systemctl is-active --quiet "leverage-probe-$service"
  done
}
psql() {
  ctr -n workspace t exec --exec-id "probe-db-$$-$RANDOM" db \
    env PGOPTIONS='-c default_transaction_read_only=on' \
    psql -XAt -v ON_ERROR_STOP=1 -U leverage -d leverage_production "$@" </dev/null
}
assert_units
# Count sweeps from this PostgreSQL process lifetime only. A healthy fresh
# backup loop may need 30 seconds after signup to publish the first dump.
for attempt in $(seq 1 50); do
  assert_units
  sweep_count=$(psql -c 'SELECT count(*) FROM sweep_runs WHERE ran_at >= pg_postmaster_start_time()')
  backup_count=$(psql -c 'SELECT count(*) FROM backup_runs')
  if (( sweep_count > 0 && backup_count > 0 )); then break; fi
  sleep 1
done
if (( sweep_count == 0 || backup_count == 0 )); then
  printf 'Missing a sweep from this boot or the initial backup.\n' >&2
  exit 1
fi
printf '%s boot: %s fresh sweep run(s), %s recorded backup(s); all four services active.\n' \
  "$phase" "$sweep_count" "$backup_count"
for service in api sweep; do
  auth=$(psql -c "SELECT bool_and(auth_method = 'scram-sha-256') FROM pg_hba_file_rules WHERE type LIKE 'host%'")
test "$auth" = t
role=$(psql -c "
    SELECT count(*) > 0 AND bool_and(usename = 'leverage_api')
    FROM pg_stat_activity WHERE application_name = 'leverage-probe-$service'
  ")
  if [[ "$role" != t ]]; then
    printf '%s has no serving session or is using the wrong database role.\n' "$service" >&2
    exit 1
  fi
done
auth=$(psql -c "SELECT bool_and(auth_method = 'scram-sha-256') FROM pg_hba_file_rules WHERE type LIKE 'host%'")
test "$auth" = t
role=$(psql -c "
  SELECT has_table_privilege('leverage_api','events','INSERT'),
    has_table_privilege('leverage_api','events','UPDATE'),
    has_table_privilege('leverage_api','events','DELETE')
")
test "$role" = 't|f|f'
printf 'API and sweep sessions use leverage_api; event INSERT allowed, UPDATE and DELETE denied.\n'
if [[ "$phase" != graceful || "${3:-}" == core-loop ]]; then
  ctr -n workspace run --rm --net-host --env-file "$state/backup.env" \
    "$api" verify-log bin/rails leverage:verify_log </dev/null
fi
assert_units
GUEST

verify_services() {
  if [[ "$mode" == core-loop ]]; then
    local result="$run_dir/$1-services.log"
    guest sudo bash -s -- "$api_image" "$1" "$mode" < "$run_dir/check-services.sh" | tee "$result"
    grep -E '^verify_log: workspace [^:]+: [0-9]+ events, replay ok, audit ok$' "$result" > "$run_dir/$1-audit"
    if [[ "$1" != initial ]]; then cmp "$run_dir/initial-audit" "$run_dir/$1-audit"; fi
  else
    guest sudo bash -s -- "$api_image" "$1" "$mode" < "$run_dir/check-services.sh"
  fi
}

if [[ "$mode" == migration ]]; then
  rehearse_migration
  exit
fi

check_board() {
  if [[ "$mode" == core-loop ]]; then
    python3 -I "$script_dir/completed-task.py" "$run_dir" > "$run_dir/$1-task.json"
    if [[ "$1" != initial ]]; then
      cmp "$run_dir/initial-task.json" "$run_dir/$1-task.json"
    fi
    printf '%s boot: authenticated Done task and its history verified.\n' "$1"
  else
    python3 -I "$run_dir/journey.py" "$run_dir"
  fi
}

start_services initial
if [[ "$mode" == core-loop ]]; then
  # The existing test creates the only owner and task in this fresh guest.
  # Its helper uses a private home, memory token store and stand-in tools.
  mac_dir="$script_dir/../../mac"
  git -C "$mac_dir" rev-parse HEAD > "$run_dir/source-commit"
  git -C "$mac_dir" status --short > "$run_dir/source-status"
  cat "$run_dir/source-commit" "$run_dir/source-status"
  isolated=(env -i PATH="$PATH" HOME="$run_dir/swift-home" CFFIXED_USER_HOME="$run_dir/swift-home"
    TMPDIR="$run_dir/tmp" LANG=en_US.UTF-8 LEVERAGE_ONLY=e2e LEVERAGE_E2E=1
    LEVERAGE_E2E_DIR="$run_dir/tests" LEVERAGE_API_URL="http://127.0.0.1:$port")
  scratch=${LEVERAGE_E2E_SCRATCH:-"$run_dir/swift-build"}
  "${isolated[@]}" swift --version
  "${isolated[@]}" swift build --package-path "$mac_dir" --build-tests --scratch-path "$scratch"
  "${isolated[@]}" swift test --package-path "$mac_dir" --skip-build --scratch-path "$scratch" \
    --filter 'CoreLoopEndToEndTests/coreLoop'
fi
check_board initial
verify_services initial
dump=$(guest sudo find /var/lib/leverage-workspace-probe/dumps -maxdepth 1 -type f -name '*.dump')
test -n "$dump"
test "$(guest sudo stat -c %a "$dump")" = 600
guest sudo cat -- "$dump" > "$run_dir/workspace.dump"
guest_sum=$(guest sudo sha256sum -- "$dump" | cut -d ' ' -f 1)
check_archive "$run_dir/workspace.dump" "$guest_sum"
printf 'External dump bytes: %s, SHA-256: %s\n' "$(wc -c < "$run_dir/workspace.dump")" "$guest_sum"

restart_and_verify() {
  /usr/bin/time -p limactl start --timeout=70s -y "$instance"
  local new_boot_id
  new_boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
  if [[ -z "$new_boot_id" || "$new_boot_id" == "$boot_id" ]]; then
    printf 'Expected a new, non-empty guest boot ID.\n' >&2
    exit 1
  fi
  start_services "$1"
  if [[ "$mode" == core-loop && "$1" == forced ]]; then
    guest sudo journalctl --boot --unit leverage-probe-db --no-pager |
      grep -F 'automatic recovery in progress' > "$run_dir/forced-postgres-recovery.log"
  fi
  check_board "$1"
  verify_services "$1"
}

boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
test -n "$boot_id"
if [[ "$mode" == core-loop ]]; then
  limactl stop --force "$instance"
  restart_and_verify forced
  boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
  test -n "$boot_id"
  stop
  restart_and_verify graceful
else
  stop
  restart_and_verify graceful
  boot_id=$(guest cat /proc/sys/kernel/random/boot_id)
  test -n "$boot_id"
  python3 -I "$run_dir/journey.py" "$run_dir" acknowledge
  limactl stop --force "$instance"
  restart_and_verify forced
fi
du -sk "$LIMA_HOME/$instance/disk"
guest free -m
stop
printf 'Rehearsal passed; stopped guest and external backup retained under %s\n' "$run_dir"
