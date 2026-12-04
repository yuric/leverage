#!/bin/bash
set -euo pipefail
umask 077
stage() {
  phase=$1
  printf '\nLEVERAGE_PROBE_STAGE %s\n' "$phase" >/dev/hvc0
}
phase=media
finish() {
  status=$?
  if [[ "$status" != 0 ]]; then echo "LEVERAGE_PROBE_FAILED $phase" >/dev/hvc0; fi
  systemctl --no-block poweroff
}
trap finish EXIT
stage media
mkdir -p /run/workspace-media /run/probe-permit
mount -o ro LABEL=cidata /run/workspace-media
mount -o ro LABEL=permit /run/probe-permit
cd /run/workspace-media
test ! -e /var/run/docker.sock
for command in docker dockerd docker-compose; do ! command -v "$command" || exit 1; done
stage offline-install
dpkg -i packages/*.deb
systemctl start containerd
ctr=(ctr -n workspace)
"${ctr[@]}" images import --base-name docker.io/library/postgres --digests --platform linux/arm64 postgres.tar
"${ctr[@]}" images import --platform linux/arm64 api.tar
pg=$(cat postgres-ref)
api=$(cat api-ref)
stage database
mode=fresh
if [[ -f guest-bridge.py ]]; then
  mode=$(cat /run/probe-permit/mode)
  case "$mode" in fresh|seed|reopen) ;; *) exit 1 ;; esac
fi
secrets=/run
if [[ "$mode" == seed || "$mode" == reopen ]]; then
  secrets=/var/lib/probe-secrets
fi
require_closed_cluster() {
  local cluster
  cluster=$("${ctr[@]}" run --rm --env LC_ALL=C \
    --mount type=bind,src=/var/lib/probe-db,dst=/var/lib/postgresql/data,options=rbind:ro \
    "$pg" closed-state pg_controldata /var/lib/postgresql/data)
  test "$(sed -n 's/^Database cluster state:[[:space:]]*//p' <<< "$cluster")" = 'shut down'
}
if [[ "$mode" == reopen ]]; then
  [[ ! -L /var/lib/probe-db && ! -L /var/lib/probe-db/PG_VERSION &&
     -f /var/lib/probe-db/PG_VERSION && -s /var/lib/probe-db/PG_VERSION ]] || exit 1
  [[ ! -L "$secrets" && -d "$secrets" && $(stat -c '%a %u' "$secrets") == '700 0' ]] || exit 1
  for file in db.env api.env; do
    [[ ! -L "$secrets/$file" && -f "$secrets/$file" && -s "$secrets/$file" &&
       $(stat -c '%a %u' "$secrets/$file") == '600 0' ]] || exit 1
  done
  require_closed_cluster
  echo 'LEVERAGE_PROBE_DB_REOPEN state=clean' >/dev/hvc0
else
  test ! -e /var/lib/probe-db
  if [[ "$mode" == seed ]]; then mkdir -m 700 "$secrets"; fi
  db_password=$(openssl rand -hex 32)
  role_password=$(openssl rand -hex 32)
  secret=$(openssl rand -hex 64)
  cat >"$secrets/db.env" <<ENV
POSTGRES_USER=leverage
POSTGRES_PASSWORD=$db_password
POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256
ENV
  cat >"$secrets/api.env" <<ENV
DATABASE_URL=postgres://leverage:$db_password@127.0.0.1:5432
API_DATABASE_URL=postgres://leverage_api:$role_password@127.0.0.1:5432
LEVERAGE_API_DB_PASSWORD=$role_password
SECRET_KEY_BASE=$secret
ENV
  install -d -m 700 /var/lib/probe-db
fi
systemd-run --quiet --unit=probe-db "${ctr[@]}" run --rm --net-host --env-file "$secrets/db.env" \
  --mount type=bind,src=/var/lib/probe-db,dst=/var/lib/postgresql/data,options=rbind:rw \
  "$pg" db docker-entrypoint.sh postgres -c listen_addresses=127.0.0.1
query() {
  "${ctr[@]}" tasks exec --exec-id "q-$$-$RANDOM" db psql -XAt -v ON_ERROR_STOP=1 -U leverage -d postgres -c "$1" </dev/null
}
# initdb starts a temporary Unix-socket server. Only the final server
# accepts TCP; wait for that transition before issuing the first SQL query.
for i in $(seq 1 90); do
  if "${ctr[@]}" tasks exec --exec-id "ready-$$-$i" db pg_isready -q -h 127.0.0.1 -U leverage -d postgres </dev/null; then break; fi
  if [[ "$i" == 90 ]]; then exit 1; fi
  sleep 1
done
test "$(query 'select 1')" = 1
stage missing-permit
if timeout 45 "${ctr[@]}" run --rm --net-host --env-file "$secrets/api.env" "$api" denied >/run/denial.log 2>&1; then exit 1; fi
grep -Fq 'Check this build' /run/denial.log
existing=0
if [[ "$mode" == reopen ]]; then existing=1; fi
test "$(query "select count(*) from pg_database where datname='leverage_production'")" = "$existing"
test "$(query "select count(*) from pg_roles where rolname='leverage_api'")" = "$existing"
if [[ "$mode" == reopen ]]; then
  echo 'LEVERAGE_PROBE_DENIED missing permit on retained database' >/dev/hvc0
else
  echo 'LEVERAGE_PROBE_DENIED missing permit before database creation' >/dev/hvc0
fi
stage permitted-start
if [[ -f guest-bridge.py ]]; then
  # The stock --net-host container receives the disposable guest's hosts
  # file. The pinned authority keeps TLS end to end with the real service.
  grep -qxF '127.0.0.2 accounts.ageoflever.com' /etc/hosts ||
    printf '\n127.0.0.2 accounts.ageoflever.com\n' >>/etc/hosts
fi
systemd-run --quiet --unit=probe-api "${ctr[@]}" run --rm --net-host --env PGAPPNAME=probe-api --env-file "$secrets/api.env" \
  --mount type=bind,src=/run/probe-permit,dst=/run/leverage-release,options=rbind:ro "$api" api
for i in $(seq 1 75); do if curl -fsS --max-time 1 http://127.0.0.1:3000/v1/health >/run/health.json; then break; fi; sleep 1; done
python3 -c 'import json; assert json.load(open("/run/health.json"))["status"] == "ok"'
test "$(curl --max-time 3 -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/v1/owner/setup)" = 404
test "$(curl --max-time 3 -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/v1/owner/board)" = 401
# An anonymous request is denied before querying the database. A well-formed,
# unissued bearer requires a real session lookup by the serving process.
test "$(query "select count(*) from pg_database where datname='leverage_production'")" = 1
test "$(query "select not (rolsuper or rolcreatedb or rolcreaterole or rolbypassrls) from pg_roles where rolname='leverage_api'")" = t
stage serving-role
started=$(query 'select clock_timestamp()')
unknown="lvo_$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')"
test "$(curl --max-time 3 -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $unknown" http://127.0.0.1:3000/v1/owner/board)" = 401
test "$(query "select count(*) > 0 and bool_and(usename='leverage_api' and datname='leverage_production') and max(query_start) >= '$started'::timestamptz from pg_stat_activity where application_name='probe-api'")" = t
echo 'LEVERAGE_PROBE_HOSTED health=200 local-setup=404 anonymous-board=401 role=leverage_api' >/dev/hvc0
stage host-probe
modprobe vmw_vsock_virtio_transport
if [[ -f guest-bridge.py ]]; then
  python3 -I guest-bridge.py &
  bridge=$!
  # Check the stock API user's DNS and TLS path before requesting a session.
  for i in $(seq 1 10); do
    if "${ctr[@]}" tasks exec --exec-id "hosted-check-$i" api curl --noproxy '*' -H 'Accept: application/json' -sS --max-time 8 \
          -o /dev/null -w '%{http_code}' https://accounts.ageoflever.com/session >/run/authority-code &&
          test "$(cat /run/authority-code)" = 401; then break; fi
    sleep 1
  done
  test "$(cat /run/authority-code)" = 401
  echo LEVERAGE_REHEARSAL_BRIDGE_READY >/dev/hvc0
  wait "$bridge"
else
  python3 -I health-bridge.py
fi
if [[ -f guest-bridge.py ]]; then
  stage shutdown-services
  for service in api db; do
    signal=SIGTERM
    if [[ "$service" == db ]]; then signal=SIGINT; fi
    "${ctr[@]}" tasks kill --signal "$signal" "$service"
    for ((attempt = 0; attempt < 25; attempt++)); do
      containers=$("${ctr[@]}" containers list -q)
      if ! grep -Fxq "$service" <<< "$containers"; then break; fi
      sleep 1
    done
    ! grep -Fxq "$service" <<< "$containers" || exit 1
  done
  test ! -e /var/lib/probe-db/postmaster.pid
  require_closed_cluster
  echo 'LEVERAGE_PROBE_DB_SHUTDOWN state=clean' >/dev/hvc0
fi
echo LEVERAGE_PROBE_OK >/dev/hvc0
